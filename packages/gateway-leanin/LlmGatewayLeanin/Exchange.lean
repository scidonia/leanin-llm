import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import LeanIn.Task.Slot
import Std.Sync.Mutex
import LlmClientLeanin
import Llm.DeepSeek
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

The finite path opens exactly one client exchange under the absolute exchange deadline, awaits its
head, drains the bounded body and reads its single terminal observation, then publishes its single
terminal result to the waiting handler; no exchange handle escapes the runner and the client
performs its own one terminal cleanup. Each dispatched finite attempt allocates one local exchange
id, releases its permit once and emits one payload-free terminal record carrying the single client
observation and delivery `.responseUnconfirmed`: the runner returns the response or sanitised error
to the route for downstream writing and cannot confirm that the downstream client received it.
Capacity refusal, spawn failure and pre-dispatch `openExchange` errors capture no observation, emit
no record and make no provider call. The streaming path opens one exchange
handle on the runner executor and hands it to the gateway's per-exchange `Handoff` owner once the
upstream head is known. A background reaper and lazy claim/shutdown paths expire only their own
pending entries, cancel and reap the exchange once, release the permit once and emit the single
payload-free exchange record. The record sets `upstreamCompleted` to `true` only when the terminal
observation outcome is `.success` after verified provider completion; an unverified clean upstream
end records one terminal record with `upstreamCompleted == false`, and observation truncation is
exposed separately on the record's `observation`. Exchange failures map to the closed sanitised
gateway rows: credential-store failures to `provider_credential_failed`, deadlines to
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

/-- Read-only observation: admission permits currently reserved. It changes no runner state and is
not read by any admission or settlement decision. -/
def inFlightCount (runner : Runner) : IO Nat :=
  runner.state.atomically do
    return (← get).inFlight

/-- Read-only observation: admitted exchanges currently awaiting terminal settlement. Every
admitted exchange holds one permit from reservation through settlement. -/
def activeExchangeCount (runner : Runner) : IO Nat :=
  inFlightCount runner

/-- Read-only observation: the fixed number of upstream carrier threads serving this runner. -/
def carrierCount (runner : Runner) : Nat :=
  LeanIn.Runtime.Carriers.count runner.carriers

/-- Read-only observation: the thread ids recorded by the fixed upstream carrier threads. -/
def carrierTids (runner : Runner) : IO (List UInt64) :=
  LeanIn.Runtime.Carriers.tids runner.carriers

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

/-- Release the permit once and emit the terminal record for an exchange that was never deposited
or whose handoff entry was already removed by a reap. -/
private def finalizeRemoved (runner : Runner) (exchangeId : Nat)
    (observation : Llm.Lifecycle.Observation) (delivery : Delivery.DeliveryOutcome) : IO Unit := do
  release runner
  emitRecord runner exchangeId observation delivery

/-- Remove an active claimed entry, release its permit once and emit its terminal record. A
repeated finalize or a finalize after shutdown reap is a no-op. -/
def finalizeClaimed (runner : Runner) (handoffId : Handoff.HandoffId) (exchangeId : Nat)
    (observation : Llm.Lifecycle.Observation) (delivery : Delivery.DeliveryOutcome) : IO Unit := do
  match ← Handoff.finish runner.handoff handoffId with
  | some _ => finalizeRemoved runner exchangeId observation delivery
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
  LeanIn.Task.Async.ofIO (finalizeRemoved runner entry.exchangeId observation delivery)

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

/-- Submit one runner operation and publish its single outcome to a fresh one-shot completion
cell. The cell is first-wins and has no bounded capacity: the spawned task always completes it
with the value or the failure, so a result can never be dropped or blocked by another cross-lane
delivery. A task failure is recorded through a guarded cleanup token as well as the synchronous
step, so a later throw still delivers exactly once. -/
private def runOnRunnerAsync {α : Type} (runner : Runner)
    (action : LeanIn.Task.Async α) : LeanIn.Runtime.Pinned α := do
  let cell ← LeanIn.Runtime.Pinned.liftIO
    (LeanIn.Task.Slot.new : IO (LeanIn.Task.Slot (Except IO.Error α)))
  let job : LeanIn.Task.Async Unit :=
    ⟨fun k ctx => do
      let fresh ← LeanIn.Task.Cancel.freshCleanup fun error => do
        let _ ← LeanIn.Task.Slot.complete cell (.error error)
        k () ctx
      let runCtx := { ctx with cancel := fresh }
      try
        action.step (fun value ctx' => do
          let _ ← LeanIn.Task.Slot.complete cell (.ok value)
          k () ctx') runCtx
      catch error =>
        let _ ← LeanIn.Task.Slot.complete cell (.error error)
        k () ctx⟩
  let spawned ← LeanIn.Runtime.Pinned.liftIO do
    try
      let _ ← LeanIn.Runtime.Handle.spawn
        (LeanIn.Runtime.handle runner.executor) .normal job
      pure true
    catch _ => pure false
  if !spawned then
    throw (.userError "the gateway runner executor refused streaming work")
  else
    match ← LeanIn.Runtime.Pinned.awaitTask (LeanIn.Task.Slot.await cell) with
    | .ok value => pure value
    | .error error => throw error

/-- Submit one control operation (cancellation or terminal observation recovery) on its own
submission path. It uses a fresh one-shot completion cell and never shares or awaits a body-data
result cell, so exhausted body-data delivery capacity cannot block or drop control progress. -/
private def runControlOnRunnerAsync {α : Type} (runner : Runner)
    (action : LeanIn.Task.Async α) : LeanIn.Runtime.Pinned α :=
  runOnRunnerAsync runner action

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
    (runControlOnRunnerAsync runner (recoverClaimedAsync runner entry deliveryFor))
    (fun _ => pure ())

/-- Wait a bounded moment for the fixed carrier set to record its thread ids so the read-only
carrier observation is complete when a runner or route is handed to its caller. -/
private partial def awaitCarrierTids (carriers : LeanIn.Runtime.Carriers 256)
    (expected : Nat) (steps : Nat) : IO Unit := do
  if (← LeanIn.Runtime.Carriers.tids carriers).length >= expected || steps == 0 then
    pure ()
  else do
    IO.sleep 1
    awaitCarrierTids carriers expected (steps - 1)

/-- Create a runner with its dedicated carrier executor and the independent handoff reaper. -/
def new (config : GatewayConfig) : IO Runner := do
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers executor 1
  awaitCarrierTids carriers 1 200
  let clientConfig : LlmClientLeanin.ClientConfig := {
    deployments := config.deployments
    requestLimits := config.requestLimits
    streamLimits := config.streamLimits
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

private partial def drainFinite (handle : LlmClientLeanin.ExchangeHandle) (acc : ByteArray) :
    LeanIn.Task.Async (Except LlmClientLeanin.ExchangeError ByteArray) := do
  match ← LlmClientLeanin.ExchangeHandle.next handle with
  | .error error => pure (.error error)
  | .ok none => pure (.ok acc)
  | .ok (some bytes) => drainFinite handle (acc ++ bytes)

/-- Reserve a permit, submit exactly one finite exchange job to the runner executor, and await
its single terminal result on the calling pinned lane. Each dispatched attempt allocates one
exchange id, captures the single client observation on success or head/drain error, releases its
permit once and emits one terminal record with delivery `.responseUnconfirmed`. A capacity
refusal, spawn failure or pre-dispatch open error makes no record, and capacity refusal or spawn
failure makes no credential lookup and no provider call. -/
def exchange (runner : Runner) (input : Llm.Request.RequestInput) :
    LeanIn.Runtime.Pinned (Except GatewayError LlmClientLeanin.FiniteResult) := do
  let reserved ← LeanIn.Runtime.Pinned.liftIO (tryReserve runner)
  if !reserved then
    pure (.error .upstreamFailed)
  else do
    let exchangeId ← LeanIn.Runtime.Pinned.liftIO (nextExchangeId runner)
    let resultCell ← LeanIn.Runtime.Pinned.liftIO
      (LeanIn.Task.Slot.new :
        IO (LeanIn.Task.Slot (Except GatewayError LlmClientLeanin.FiniteResult)))
    let outcomeRef ← LeanIn.Runtime.Pinned.liftIO
      (IO.mkRef (none : Option (Except GatewayError LlmClientLeanin.FiniteResult)))
    let observationRef ← LeanIn.Runtime.Pinned.liftIO
      (IO.mkRef (none : Option Llm.Lifecycle.Observation))
    let deadlineMs := runner.exchangeDeadlineMs
    let job : LeanIn.Task.Async Unit := do
      let body : LeanIn.Task.Async Unit := do
        let result : Except GatewayError LlmClientLeanin.FiniteResult ← do
          match ← LlmClientLeanin.Client.openExchange runner.client input
              { deadlineMs := some deadlineMs } with
          | .error error =>
              pure (.error (mapClientError error))
          | .ok handle =>
              match ← LlmClientLeanin.ExchangeHandle.head handle with
              | .error error =>
                  let observation ← LlmClientLeanin.ExchangeHandle.result handle
                  LeanIn.Task.Async.ofIO (observationRef.set (some observation))
                  pure (.error (mapClientError error))
              | .ok head =>
                  match ← drainFinite handle ByteArray.empty with
                  | .error error =>
                      let observation ← LlmClientLeanin.ExchangeHandle.result handle
                      LeanIn.Task.Async.ofIO (observationRef.set (some observation))
                      pure (.error (mapClientError error))
                  | .ok body =>
                      let observation ← LlmClientLeanin.ExchangeHandle.result handle
                      LeanIn.Task.Async.ofIO (observationRef.set (some observation))
                      pure (.ok { head := head, body := body, observation := observation })
        LeanIn.Task.Async.ofIO (outcomeRef.set (some result))
      let fin : LeanIn.Task.Async Unit := do
        let mapped ← LeanIn.Task.Async.ofIO do
          let outcome? ← outcomeRef.get
          let outcome := outcome?.getD (.error .upstreamFailed)
          let observation? ← observationRef.get
          release runner
          match observation? with
          | some observation =>
              emitRecord runner exchangeId observation .responseUnconfirmed
          | none => pure ()
          pure outcome
        LeanIn.Task.Async.ofIO do
          let _ ← LeanIn.Task.Slot.complete resultCell mapped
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
    else
      LeanIn.Runtime.Pinned.awaitTask (LeanIn.Task.Slot.await resultCell)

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

/-- Await the client's single terminal observation on the control path. -/
def result (runner : Runner) (handle : LlmClientLeanin.ExchangeHandle) :
    LeanIn.Runtime.Pinned Llm.Lifecycle.Observation :=
  runControlOnRunnerAsync runner (LlmClientLeanin.ExchangeHandle.result handle)

/-- First-wins cancellation of the client exchange on its separate control submission path,
waiting for its one cleanup release. The upstream exchange settles cancelled at most once and its
permit is released once by the owning handoff finalize. -/
def cancel (runner : Runner) (handle : LlmClientLeanin.ExchangeHandle) :
    LeanIn.Runtime.Pinned Unit :=
  LeanIn.Runtime.Pinned.handle
    (runControlOnRunnerAsync runner (LlmClientLeanin.ExchangeHandle.cancel handle))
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
  LeanIn.Runtime.Pinned.liftIO (finalizeRemoved runner entry.exchangeId observation delivery)

end Runner

end Exchange

end LlmGatewayLeanin
