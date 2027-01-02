import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import LeanIn.Task.Slot
import Std.Sync.Mutex
import LlmClientLeanin
import Llm.DeepSeek
import Llm.OpenAI
import LlmGatewayLeanin.Config
import LlmGatewayLeanin.Error
import LlmGatewayLeanin.Delivery
import LlmGatewayLeanin.Handoff

/-!
# `LlmGatewayLeanin.Exchange`

The bounded exchange runner over the direct LeanIn client. It owns one dedicated carrier
executor, a bounded FIFO permit pool (`maxInFlight`), one `LlmClientLeanin.Client` built from the
immutable deployment registry, gateway request limits and the provider-selected DeepSeek and
OpenAI credential lookups (the OpenAI store serves both OpenAI Chat and OpenAI Responses), and
the per-exchange handoff owner. A permit is reserved before a job is submitted; a full or stopped
runner refuses before any credential lookup or provider call.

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
provider code-or-type extracted through the operation-aware classification selected by the
planned or observed provider and operation: `Llm.DeepSeek.parseFiniteSnapshot` /
`Llm.OpenAI.parseFiniteSnapshot` for Chat Completions and
`Llm.OpenAI.Responses.parseFiniteSnapshot` with `Llm.OpenAI.errorCodeOrType` for OpenAI
Responses; upstream 401/403 map to the gateway-side `upstream_credential_failed` row, and every
other non-success finite outcome stays `upstream_failed`.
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

/-- Extract the bounded provider error code-or-type from a non-200 finite response body,
dispatching on the planned or observed provider and operation. Unknown combinations yield
`none`. -/
def providerErrorCodeOrType (provider : Llm.Deployment.ProviderId)
    (operation : Llm.Deployment.Operation) (body : ByteArray) : Option String :=
  match provider.value, operation with
  | "deepseek", .chatCompletions =>
      match Llm.DeepSeek.parseFiniteSnapshot body with
      | .ok snapshot =>
          Llm.DeepSeek.errorCodeOrType snapshot.errorEventCode snapshot.errorEventType
      | .error _ => none
  | "openai", .chatCompletions =>
      match Llm.OpenAI.parseFiniteSnapshot body with
      | .ok snapshot =>
          Llm.OpenAI.errorCodeOrType snapshot.errorEventCode snapshot.errorEventType
      | .error _ => none
  | "openai", .responses =>
      match Llm.OpenAI.Responses.parseFiniteSnapshot body with
      | .ok snapshot =>
          Llm.OpenAI.errorCodeOrType snapshot.errorEventCode snapshot.errorEventType
      | .error _ => none
  | _, _ => none

private def providerCode? (finite : LlmClientLeanin.FiniteResult) : Option String :=
  match finite.observation.outcome with
  | .providerError _ (some code) => some code
  | .providerError (some _) none =>
      providerErrorCodeOrType finite.observation.provider finite.observation.operation
        finite.body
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

/-- The result of one bounded runner shutdown: `complete` is true only when every admitted exchange
settled (one permit release and one terminal record where an observation exists) before the
configured wall-clock deadline; otherwise `remaining` names the admitted exchange ids still live. -/
structure ShutdownReport where
  /-- Whether every admitted exchange settled within the shutdown deadline. -/
  complete : Bool
  /-- The exchange ids of admitted exchanges still unsettled at the deadline. -/
  remaining : List Nat
deriving DecidableEq, Repr

namespace ShutdownReport

/-- Read-only observation: the number of admitted exchanges left unsettled. -/
def remainingCount (report : ShutdownReport) : Nat :=
  report.remaining.length

/-- The explicit bounded incomplete-shutdown diagnostic, naming the remaining count and ids. -/
def diagnostic (report : ShutdownReport) : String :=
  if report.complete then "gateway shutdown complete"
  else
    s!"incomplete gateway shutdown: {report.remaining.length} admitted exchange(s) remain unsettled: {report.remaining}"

end ShutdownReport

/-- The phase of one admitted exchange used by shutdown settlement to derive its terminal delivery
outcome when the shutdown control path wins the single settlement. -/
private inductive AdmissionStage where
  | finite
  | streamingPreDeposit
  | handoffPending
  | handoffClaimed

/-- One admitted exchange held in the runner's private settlement registry from permit reservation
through terminal settlement. `resolving` makes settlement first-wins; the entry remains until its
permit release and terminal record have completed. -/
private structure Admission where
  exchangeId : Nat
  stage : AdmissionStage
  handle? : Option LlmClientLeanin.ExchangeHandle := none
  resolving : Bool := false
  cancelDispatched : Bool := false

private structure RunnerState where
  inFlight : Nat := 0
  stopped : Bool := false
  nextExchangeId : Nat := 0
  admissions : List Admission := []
  lastShutdown : Option ShutdownReport := none
  shutdownFinished : Bool := false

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
  shutdownDeadlineMs : Nat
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

private def safeOpenAICredentialStore (config : GatewayConfig) :
    Llm.Deployment.CredentialRef →
      IO (Except LlmClientLeanin.CredentialError Llm.OpenAI.Credential) :=
  fun reference => do
    try
      config.openAICredentialStore reference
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

/-- Read-only observation: admitted exchange ids still held by the settlement registry. -/
def shutdownRemainingIds (runner : Runner) : IO (List Nat) :=
  runner.state.atomically do
    return (← get).admissions.map fun (entry : Admission) => entry.exchangeId

/-- Read-only observation: number of admitted exchanges still awaiting settlement. -/
def shutdownIncompleteCount (runner : Runner) : IO Nat :=
  runner.state.atomically do
    return (← get).admissions.length

/-- Read-only observation: whether any admitted exchange remains unsettled. -/
def shutdownIncomplete (runner : Runner) : IO Bool := do
  pure ((← shutdownIncompleteCount runner) != 0)

/-- Read-only observation: the last shutdown report, when shutdown has been called. -/
def lastShutdownReport (runner : Runner) : IO (Option ShutdownReport) :=
  runner.state.atomically do
    return (← get).lastShutdown

/-- Read-only observation: whether one admitted exchange is still held by the registry. -/
def admissionActive (runner : Runner) (exchangeId : Nat) : IO Bool :=
  runner.state.atomically do
    let st ← get
    match st.admissions.find? (fun entry => entry.exchangeId == exchangeId) with
    | some entry => return !entry.resolving
    | none => return false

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

private def admitWithStage (runner : Runner) (stage : AdmissionStage) : IO (Option Nat) :=
  runner.state.atomically do
    let current ← get
    if current.stopped || current.inFlight >= runner.maxInFlight then
      return none
    let exchangeId := current.nextExchangeId
    let entry : Admission := { exchangeId := exchangeId, stage := stage }
    set { current with
      inFlight := current.inFlight + 1
      nextExchangeId := exchangeId + 1
      admissions := entry :: current.admissions }
    return some exchangeId

/-- Admit one finite exchange: reserve one permit, allocate its exchange id and register it in
the runner's settlement registry atomically before any credential lookup or dispatch. -/
def admitFinite (runner : Runner) : IO (Option Nat) :=
  admitWithStage runner .finite

/-- Admit one streaming exchange: reserve one permit, allocate its exchange id and register it in
the runner's settlement registry atomically before any credential lookup or dispatch. -/
def admitStreaming (runner : Runner) : IO (Option Nat) :=
  admitWithStage runner .streamingPreDeposit

private def updateAdmission (runner : Runner) (exchangeId : Nat)
    (update : Admission → Admission) : IO Unit :=
  runner.state.atomically do
    let st ← get
    set { st with
      admissions := st.admissions.map fun (entry : Admission) =>
        if entry.exchangeId == exchangeId && !entry.resolving then update entry else entry }

/-- Register the client exchange handle of an admitted exchange so shutdown can cancel it through
the control path before it deposits or settles. -/
def registerAdmittedHandle (runner : Runner) (exchangeId : Nat)
    (handle : LlmClientLeanin.ExchangeHandle) : IO Unit :=
  updateAdmission runner exchangeId fun entry => { entry with handle? := some handle }

/-- Mark an admitted streaming exchange as deposited into the handoff owner, awaiting producer
claim. -/
def markAdmittedHandoffPending (runner : Runner) (exchangeId : Nat) : IO Unit :=
  updateAdmission runner exchangeId fun entry => { entry with stage := .handoffPending }

/-- Mark an admitted streaming exchange as claimed by its producer. -/
def markAdmittedHandoffClaimed (runner : Runner) (exchangeId : Nat) : IO Unit :=
  updateAdmission runner exchangeId fun entry => { entry with stage := .handoffClaimed }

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

/-- Release the permit once and emit the terminal record for a legacy exchange that was never
registered in the settlement registry (used by direct handoff-owner tests). -/
private def finalizeRemoved (runner : Runner) (exchangeId : Nat)
    (observation : Llm.Lifecycle.Observation) (delivery : Delivery.DeliveryOutcome) : IO Unit := do
  release runner
  emitRecord runner exchangeId observation delivery

private def deliveryForStage (stage : AdmissionStage)
    (observation? : Option Llm.Lifecycle.Observation) : Delivery.DeliveryOutcome :=
  match stage with
  | .finite => .responseUnconfirmed
  | .streamingPreDeposit =>
      match observation? with
      | some observation =>
          if observation.outcome == .deadline then .deadline else .preCommitError
      | none => .preCommitError
  | .handoffPending => .notRun
  | .handoffClaimed => .closedEarly

/-- Terminal settlement of one admitted exchange, first-wins: claim the registry entry, release
its single permit, emit its single terminal record when an observation exists, then remove the
entry. A claim after another settlement claimed or removed the entry is a no-op. -/
private def settleAdmission (runner : Runner) (exchangeId : Nat)
    (observation? : Option Llm.Lifecycle.Observation)
    (delivery? : Option Delivery.DeliveryOutcome) : IO Bool := do
  let claimed? ← runner.state.atomically do
    let st ← get
    match st.admissions.find? (fun entry => entry.exchangeId == exchangeId) with
    | none => return none
    | some entry =>
        if entry.resolving then return none
        else
          set { st with
            admissions := st.admissions.map fun (candidate : Admission) =>
              if candidate.exchangeId == exchangeId then
                { candidate with resolving := true }
              else candidate }
          return some entry
  match claimed? with
  | none => return false
  | some entry =>
      let delivery :=
        match delivery? with
        | some outcome => outcome
        | none => deliveryForStage entry.stage observation?
      release runner
      match observation? with
      | some observation => emitRecord runner exchangeId observation delivery
      | none => pure ()
      runner.state.atomically do
        let st ← get
        set { st with
          admissions := st.admissions.filter fun (candidate : Admission) =>
            candidate.exchangeId != exchangeId }
      return true

/-- Settle one admitted exchange with its observation and explicit delivery outcome, first-wins. -/
def settleAdmitted (runner : Runner) (exchangeId : Nat)
    (observation : Llm.Lifecycle.Observation) (delivery : Delivery.DeliveryOutcome) : IO Unit := do
  let _ ← settleAdmission runner exchangeId (some observation) (some delivery)
  pure ()

/-- Settle one admitted exchange with its observation and the stage-derived pre-commit delivery
outcome, first-wins. -/
def settleAdmittedPreCommit (runner : Runner) (exchangeId : Nat)
    (observation : Llm.Lifecycle.Observation) : IO Unit := do
  let _ ← settleAdmission runner exchangeId (some observation) none
  pure ()

/-- Settle one admitted exchange that produced no observation: release its single permit with no
terminal record, first-wins. -/
def settleAdmittedNoObservation (runner : Runner) (exchangeId : Nat) : IO Unit := do
  let _ ← settleAdmission runner exchangeId none none
  pure ()

private def finalizeHandoffEntry (runner : Runner) (entry : Handoff.Entry)
    (observation : Llm.Lifecycle.Observation) (delivery : Delivery.DeliveryOutcome) : IO Unit := do
  if entry.runnerAdmitted then
    settleAdmitted runner entry.exchangeId observation delivery
  else
    finalizeRemoved runner entry.exchangeId observation delivery

/-- Remove an active claimed entry, release its permit once and emit its terminal record. A
repeated finalize or a finalize after shutdown reap is a no-op. -/
def finalizeClaimed (runner : Runner) (handoffId : Handoff.HandoffId) (exchangeId : Nat)
    (observation : Llm.Lifecycle.Observation) (delivery : Delivery.DeliveryOutcome) : IO Unit := do
  match ← Handoff.finish runner.handoff handoffId with
  | some entry =>
      if entry.runnerAdmitted then
        settleAdmitted runner exchangeId observation delivery
      else
        finalizeRemoved runner exchangeId observation delivery
  | none =>
      let _ ← settleAdmission runner exchangeId (some observation) (some delivery)
      pure ()

/-- Remove an active entry and release its permit without a record when no observation could be
obtained. -/
def releaseClaimedOnly (runner : Runner) (handoffId : Handoff.HandoffId) : IO Unit := do
  match ← Handoff.finish runner.handoff handoffId with
  | some entry =>
      if entry.runnerAdmitted then
        settleAdmittedNoObservation runner entry.exchangeId
      else
        release runner
  | none => pure ()

private def reapEntryAsync (runner : Runner) (entry : Handoff.Entry)
    (delivery : Delivery.DeliveryOutcome) : LeanIn.Task.Async Unit := do
  let _ ← LlmClientLeanin.ExchangeHandle.cancel entry.handle
  let observation ← LlmClientLeanin.ExchangeHandle.result entry.handle
  LeanIn.Task.Async.ofIO (finalizeHandoffEntry runner entry observation delivery)

private def spawnReapAsync (runner : Runner) (entry : Handoff.Entry)
    (delivery : Delivery.DeliveryOutcome) : IO Unit := do
  try
    let _ ← LeanIn.Runtime.Handle.spawn (LeanIn.Runtime.handle runner.executor) .normal
      (reapEntryAsync runner entry delivery)
    pure ()
  catch _ =>
    pure ()

/-- Reap every pending entry whose own handoff deadline passed asynchronously on the runner
executor; the independent reaper loop uses it without blocking its own thread. -/
private def reapExpiredNow (runner : Runner) : IO Unit := do
  let entries ← Handoff.reapExpired runner.handoff
  for entry in entries do
    spawnReapAsync runner entry .notRun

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

/-- The effective upstream client drain deadline: bounded by the configured
`drainDeadlineMs` and strictly below the configured shutdown wall-clock budget (at most a
quarter of it, with a 1 ms share for budgets above 1 ms and immediate force-close for a 1 ms
budget) so upstream cancel/cleanup settles within `shutdownDeadlineMs` for every positive
configured value, including when several admitted exchanges cancel concurrently. -/
private def effectiveClientDrainDeadlineMs (config : GatewayConfig) : Nat :=
  let shutdownShare :=
    if config.shutdownDeadlineMs <= 1 then 0
    else max 1 (config.shutdownDeadlineMs / 4)
  min config.drainDeadlineMs shutdownShare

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
    openAICredentialStore := safeOpenAICredentialStore config
    hooks := config.hooks
    clock := config.clock
    caFile := config.caFile
    serverName := config.serverName
    connectTimeout := Std.Time.Millisecond.Offset.ofNat config.connectTimeoutMs
    drainDeadlineMs := effectiveClientDrainDeadlineMs config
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
    shutdownDeadlineMs := config.shutdownDeadlineMs
    clock := config.clock
    handoff := handoff
    observer := config.onExchange
    reaperStop := reaperStop
    reaperTask := reaperTaskRef
  }
  let task ← IO.asTask (reaperLoop runner) _root_.Task.Priority.dedicated
  reaperTaskRef.set (some task)
  pure runner

private partial def awaitRootTaskBounded {α : Type}
    (task : _root_.Task (Except IO.Error α)) (deadlineNs : Nat) : IO Bool := do
  if ← IO.hasFinished task then
    try
      let _ ← IO.wait task
      pure ()
    catch _ => pure ()
    return true
  else
    let nowNs ← IO.monoNanosNow
    if nowNs >= deadlineNs then
      return false
    else do
      IO.sleep 1
      awaitRootTaskBounded task deadlineNs

/-- Claim the one shutdown cancellation dispatch for an admitted exchange and return its handle
when it is ready to be cancelled through the control path. -/
private def claimCancellationDispatch (runner : Runner) (exchangeId : Nat) :
    IO (Option LlmClientLeanin.ExchangeHandle) :=
  runner.state.atomically do
    let st ← get
    match st.admissions.find? (fun entry => entry.exchangeId == exchangeId) with
    | none => return none
    | some entry =>
        if entry.resolving || entry.cancelDispatched then return none
        else
          match entry.handle? with
          | none => return none
          | some handle =>
              set { st with
                admissions := st.admissions.map fun (candidate : Admission) =>
                  if candidate.exchangeId == exchangeId then
                    { candidate with cancelDispatched := true }
                  else candidate }
              return some handle

private def resetCancellationDispatch (runner : Runner) (exchangeId : Nat) : IO Unit :=
  runner.state.atomically do
    let st ← get
    set { st with
      admissions := st.admissions.map fun (candidate : Admission) =>
        if candidate.exchangeId == exchangeId then
          { candidate with cancelDispatched := false }
        else candidate }

private def dispatchShutdownCancel (runner : Runner) (exchangeId : Nat)
    (handle : LlmClientLeanin.ExchangeHandle) : IO Bool := do
  let task : LeanIn.Task.Async Unit := do
    let _ ← LlmClientLeanin.ExchangeHandle.cancel handle
    let observation ← LlmClientLeanin.ExchangeHandle.result handle
    LeanIn.Task.Async.ofIO do
      let _ ← settleAdmission runner exchangeId (some observation) none
      pure ()
  try
    let _ ← LeanIn.Runtime.Handle.spawn
      (LeanIn.Runtime.handle runner.executor) .normal task
    pure true
  catch _ =>
    resetCancellationDispatch runner exchangeId
    pure false

private partial def drainShutdown (runner : Runner) (deadlineNs : Nat) : IO Unit := do
  let entries ← runner.state.atomically do
    return (← get).admissions
  if entries.isEmpty then
    pure ()
  else do
    for entry in entries do
      if !entry.resolving then
        match ← claimCancellationDispatch runner entry.exchangeId with
        | none => pure ()
        | some handle =>
            let _ ← dispatchShutdownCancel runner entry.exchangeId handle
            pure ()
    let stillLive ← runner.state.atomically do
      return !(← get).admissions.isEmpty
    if !stillLive then
      pure ()
    else
      let nowNs ← IO.monoNanosNow
      if nowNs >= deadlineNs then
        pure ()
      else do
        IO.sleep 1
        drainShutdown runner deadlineNs

/-- Stop admitting exchanges, cancel and settle every admitted finite and streaming exchange
through the separate control path, await every single settlement within the configured bounded
wall-clock deadline, then stop and join the runner carriers only after all settlements have
released their permits and emitted their records. Returns an explicit bounded incomplete-shutdown
report naming the remaining count and ids when the deadline expires, without duplicating a record
or releasing a live exchange's permit. A repeated shutdown after completion is a no-op. -/
def shutdown (runner : Runner) : IO ShutdownReport := do
  let finished? ← runner.state.atomically do
    let st ← get
    if st.shutdownFinished then return some st.lastShutdown else return none
  match finished? with
  | some (some report) => return report
  | _ => pure ()
  let startNs ← IO.monoNanosNow
  let deadlineNs := startNs + runner.shutdownDeadlineMs * 1000000
  try Handoff.stopAccepting runner.handoff catch _ => pure ()
  runner.state.atomically do
    let st ← get
    set { st with
      stopped := true
      admissions := st.admissions.map fun (entry : Admission) =>
        { entry with cancelDispatched := false } }
  try runner.reaperStop.set true catch _ => pure ()
  let taken ← try Handoff.takeAll runner.handoff catch _ => pure []
  for entry in taken do
    if !entry.runnerAdmitted then
      let delivery : Delivery.DeliveryOutcome :=
        match entry.phase with
        | .pending => .notRun
        | .claimed => .closedEarly
      try
        let _ ← LeanIn.Runtime.Handle.spawn
          (LeanIn.Runtime.handle runner.executor) .normal
          (reapEntryAsync runner entry delivery)
        pure ()
      catch _ => pure ()
  drainShutdown runner deadlineNs
  let remaining ← runner.state.atomically do
    return (← get).admissions.map fun (entry : Admission) => entry.exchangeId
  if remaining.isEmpty then
    match ← runner.reaperTask.get with
    | some task =>
        let _ ← awaitRootTaskBounded task deadlineNs
        pure ()
    | none => pure ()
    try LeanIn.Runtime.Carriers.stop runner.carriers catch _ => pure ()
    try LeanIn.Runtime.Carriers.join runner.carriers catch _ => pure ()
    let report : ShutdownReport := { complete := true, remaining := [] }
    runner.state.atomically do
      let st ← get
      set { st with lastShutdown := some report, shutdownFinished := true }
    pure report
  else
    let report : ShutdownReport := { complete := false, remaining := remaining }
    runner.state.atomically do
      let st ← get
      set { st with lastShutdown := some report }
    pure report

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
  match ← LeanIn.Runtime.Pinned.liftIO (admitFinite runner) with
  | none =>
      pure (.error .upstreamFailed)
  | some exchangeId =>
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
              LeanIn.Task.Async.ofIO (registerAdmittedHandle runner exchangeId handle)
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
          match observation? with
          | some observation =>
              settleAdmitted runner exchangeId observation .responseUnconfirmed
          | none => settleAdmittedNoObservation runner exchangeId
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
        settleAdmittedNoObservation runner exchangeId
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
  LeanIn.Runtime.Pinned.liftIO
    (finalizeHandoffEntry runner entry observation delivery)

end Runner

end Exchange

end LlmGatewayLeanin
