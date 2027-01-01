import LeanIn.Runtime.Clock
import Llm.Instrumentation
import LlmClientLeanin
import Std.Sync.Mutex

/-!
# `LlmGatewayLeanin.Handoff`

The per-exchange handler-to-producer handoff owner. A handler reserves a bounded pending slot
before dispatch, deposits the opened exchange under its own absolute expiry on the configured
clock once the upstream head is known, and returns a streaming plan. The producer claims the
entry atomically at most once; claiming an expired, reaped or already-claimed entry is refused
without reading or releasing the exchange a second time. Each entry expires independently, so a
failed head write for one connection leaves every other pending or claimed entry untouched.
-/

namespace LlmGatewayLeanin

namespace Handoff

/-- The local handoff ticket. -/
abbrev HandoffId := Nat

/-- The phase of an exchange's handoff entry. -/
inductive Phase where
  /-- The handler deposited the exchange and its producer has not claimed it yet. -/
  | pending
  /-- The producer claimed the exchange and owns its delivery loop. -/
  | claimed
deriving DecidableEq, Repr

/-- One active handoff entry: its ticket, exchange id, client handle, phase and absolute expiry. -/
structure Entry where
  /-- The local handoff ticket. -/
  id : HandoffId
  /-- The local gateway exchange id. -/
  exchangeId : Nat
  /-- The direct client exchange handle owned across the handoff. -/
  handle : LlmClientLeanin.ExchangeHandle
  /-- The gateway ingress boundary handle owned by the depositing request. -/
  ingressHandle : Llm.Instrumentation.IngressHandle
  /-- Whether the entry is pending producer entry or claimed. -/
  phase : Phase
  /-- The absolute expiry on the configured clock, in nanoseconds. -/
  expiryNs : Nat

/-- The outcome of an atomic claim attempt. -/
inductive ClaimResult where
  /-- The producer now owns the entry's exchange. -/
  | claimed (entry : Entry)
  /-- The entry expired before the claim; the caller reaps it once. -/
  | expired (entry : Entry)
  /-- The ticket is unknown, already claimed or already reaped. -/
  | refused

private structure OwnerState where
  nextId : Nat := 0
  reservations : List HandoffId := []
  entries : List Entry := []
  stopped : Bool := false

/-- The bounded per-exchange handoff owner. -/
structure HandoffOwner where
  state : Std.Mutex OwnerState
  clock : LeanIn.Runtime.Clock
  handoffDeadlineMs : Nat
  maxPendingHandoffs : Nat

/-- Create a handoff owner with the configured clock, expiry and pending-handoff bound. -/
def new (clock : LeanIn.Runtime.Clock) (handoffDeadlineMs : Nat)
    (maxPendingHandoffs : Nat) : IO HandoffOwner := do
  let state ← Std.Mutex.new ({} : OwnerState)
  pure {
    state := state
    clock := clock
    handoffDeadlineMs := handoffDeadlineMs
    maxPendingHandoffs := maxPendingHandoffs
  }

private def pendingCount (st : OwnerState) : Nat :=
  st.reservations.length +
    (st.entries.filter fun entry => entry.phase == .pending).length

/-- Reserve one bounded pending-handoff slot before dispatch. -/
def reserve (owner : HandoffOwner) : IO (Option HandoffId) :=
  owner.state.atomically do
    let st ← get
    if st.stopped || pendingCount st >= owner.maxPendingHandoffs then
      return none
    else
      let id := st.nextId
      set { st with nextId := id + 1, reservations := id :: st.reservations }
      return some id

/-- Release a reservation that was never deposited. -/
def cancelReservation (owner : HandoffOwner) (id : HandoffId) : IO Unit :=
  owner.state.atomically do
    let st ← get
    set { st with reservations := st.reservations.filter (fun entry => entry != id) }

/-- Deposit the opened exchange under `id`, recording its absolute expiry from the configured
clock. Returns `false` when the reservation is unknown or the owner stopped accepting work. -/
def deposit (owner : HandoffOwner) (id : HandoffId) (exchangeId : Nat)
    (handle : LlmClientLeanin.ExchangeHandle)
    (ingressHandle : Llm.Instrumentation.IngressHandle) : IO Bool := do
  let now ← owner.clock.now
  let expiryNs := now + owner.handoffDeadlineMs * 1000000
  owner.state.atomically do
    let st ← get
    if !st.reservations.contains id then
      return false
    else
      let reservations := st.reservations.filter (fun entry => entry != id)
      if st.stopped then
        set { st with reservations := reservations }
        return false
      else
        let entry : Entry := {
          id := id
          exchangeId := exchangeId
          handle := handle
          ingressHandle := ingressHandle
          phase := .pending
          expiryNs := expiryNs
        }
        set { st with
          reservations := reservations
          entries := st.entries ++ [entry] }
        return true

/-- Atomically claim one entry for its producer. An expired pending entry is removed and marked
finalized and returned as `.expired` for the caller's single reap; a claimed, reaped or unknown
ticket is refused. -/
def claim (owner : HandoffOwner) (id : HandoffId) : IO ClaimResult := do
  let now ← owner.clock.now
  owner.state.atomically do
    let st ← get
    match st.entries.find? (fun entry => entry.id == id) with
    | none => return ClaimResult.refused
    | some entry =>
        match entry.phase with
        | .claimed => return ClaimResult.refused
        | .pending =>
            if now >= entry.expiryNs then
              set { st with
                entries := st.entries.filter (fun candidate => candidate.id != id) }
              return ClaimResult.expired entry
            else
              let updated := { entry with phase := .claimed }
              set { st with
                entries := st.entries.map fun (candidate : Entry) =>
                  if candidate.id == id then updated else candidate }
              return ClaimResult.claimed updated

/-- Remove and return every pending entry whose own expiry has passed. Claimed entries are never
reaped by the handoff deadline. -/
def reapExpired (owner : HandoffOwner) : IO (List Entry) := do
  let now ← owner.clock.now
  owner.state.atomically do
    let st ← get
    let expired := st.entries.filter fun entry =>
      entry.phase == .pending && now >= entry.expiryNs
    if expired.isEmpty then
      return []
    else
      let ids := expired.map (fun entry => entry.id)
      set { st with
        entries := st.entries.filter (fun entry => !ids.contains entry.id) }
      return expired

/-- Remove one active entry as it reaches its terminal record. Returns the entry only to the
first caller; a claimed, reaped or already finalized ticket returns `none`. -/
def finish (owner : HandoffOwner) (id : HandoffId) : IO (Option Entry) :=
  owner.state.atomically do
    let st ← get
    match st.entries.find? (fun entry => entry.id == id) with
    | none => return none
    | some entry =>
        set { st with
          entries := st.entries.filter (fun candidate => candidate.id != id) }
        return some entry

/-- Stop accepting new reservations and deposits; existing entries remain for shutdown reap. -/
def stopAccepting (owner : HandoffOwner) : IO Unit :=
  owner.state.atomically do
    let st ← get
    set { st with stopped := true }

/-- Remove and return every active entry for shutdown reaping. -/
def takeAll (owner : HandoffOwner) : IO (List Entry) :=
  owner.state.atomically do
    let st ← get
    let entries := st.entries
    if entries.isEmpty then
      set { st with reservations := [], stopped := true }
      return []
    else
      set { st with
        entries := []
        reservations := []
        stopped := true }
      return entries

end Handoff

end LlmGatewayLeanin
