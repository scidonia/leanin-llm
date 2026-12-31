import LeanIn.Task.Sync
import Std.Sync.Mutex

namespace HandoffExperiment

/-- Render an `IO.Error` with its constructor so records and reports keep the failure kind. -/
def describeError : IO.Error → String
  | .userError message => "userError:" ++ message
  | other => toString other

/-- How a claimed exchange reached its single terminal record. -/
inductive TerminalOutcome where
  | completed
  | failed (detail : String)
  | abandoned
deriving Repr, BEq

/-- The single terminal record an exchange receives. -/
structure TerminalRecord where
  /-- The exchange key the record belongs to. -/
  key : String
  /-- The first-wins terminal outcome. -/
  outcome : TerminalOutcome
deriving Repr, BEq

/-- A claimed exchange handle, identified by its exchange key. -/
structure Exchange where
  /-- The unique exchange key this handle was claimed under. -/
  key : String
deriving Repr, BEq

/-- The phase of an exchange that is still active (not yet terminal). -/
inductive ExchangePhase where
  | claimed
  | committed
deriving Repr, BEq

private structure OwnerState where
  active : List (String × ExchangePhase) := []
  records : Array TerminalRecord := #[]
  permitsInUse : Nat := 0
  producerEntries : Nat := 0
  abandonedReaps : Nat := 0
  duplicateClaimRefusals : Nat := 0
  capacityRefusals : Nat := 0

/-- Observable owner counters. `claimed` and `committed` count the currently active exchanges in
that phase; `terminalRecordCount` counts every first-wins terminal record. -/
structure Stats where
  permitsInUse : Nat
  claimed : Nat
  committed : Nat
  producerEntries : Nat
  terminalRecordCount : Nat
  abandonedReaps : Nat
  duplicateClaimRefusals : Nat
  capacityRefusals : Nat
deriving Repr, BEq

/-- A bounded claim-once exchange owner. The semaphore bounds in-flight exchanges; the mutex
guards the exchange table and every first-wins transition. The owner spawns no task. -/
structure Owner where
  permits : LeanIn.Task.Sync.Semaphore
  state : Std.Mutex OwnerState

namespace Owner

/-- Releasing a permit wakes no waiter here: claims only try to acquire and never park. -/
private def noPush : LeanIn.Task.Item → BaseIO Unit := fun _ => pure ()

private def known (st : OwnerState) (key : String) : Bool :=
  st.active.any (fun entry => entry.1 == key)
    || st.records.any (fun record => record.key == key)

/-- Create an owner with `capacity` permits available for simultaneous claimed exchanges. -/
def new (capacity : Nat) : IO Owner := do
  let permits ← LeanIn.Task.Sync.Semaphore.new capacity
  let state ← Std.Mutex.new ({} : OwnerState)
  pure { permits := permits, state := state }

/-- Claim `key` if it has never been claimed and a permit is available. A duplicate key or an
exhausted permit pool is refused without consuming a permit or changing the exchange table. -/
def claim (owner : Owner) (key : String) : IO (Option Exchange) := do
  owner.state.atomically do
    let st ← get
    if known st key then
      set { st with duplicateClaimRefusals := st.duplicateClaimRefusals + 1 }
      return none
    else do
      let acquired ← MonadLift.monadLift
        (LeanIn.Task.Sync.Semaphore.tryAcquire owner.permits)
      if acquired then
        set { st with
          active := (key, .claimed) :: st.active
          permitsInUse := st.permitsInUse + 1 }
        return some { key := key }
      else
        set { st with capacityRefusals := st.capacityRefusals + 1 }
        return none

/-- Commit an exchange to its producer. Returns `true` only for the first caller for this
exchange; a later caller returns `false` without entering the producer. -/
def enterProducer (owner : Owner) (exchange : Exchange) : IO Bool := do
  owner.state.atomically do
    let st ← get
    match st.active.find? (fun entry => entry.1 == exchange.key) with
    | some (_, phase) =>
        match phase with
        | .claimed =>
            let active := st.active.map fun entry =>
              if entry.1 == exchange.key then
                (entry.1, ExchangePhase.committed)
              else
                entry
            set { st with
              active := active
              producerEntries := st.producerEntries + 1 }
            return true
        | .committed => return false
    | none => return false

/-- Record the one terminal outcome for an exchange and release its permit once. A finish after
an earlier finish or after reap leaves the existing record and permit count unchanged. -/
def finish (owner : Owner) (exchange : Exchange) (outcome : TerminalOutcome) : IO Unit := do
  let releasePermit ← owner.state.atomically do
    let st ← get
    if st.records.any (fun record => record.key == exchange.key) then
      return false
    else
      match st.active.find? (fun entry => entry.1 == exchange.key) with
      | none => return false
      | some _ =>
          set { st with
            active := st.active.filter (fun entry => entry.1 != exchange.key)
            records := st.records.push { key := exchange.key, outcome := outcome }
            permitsInUse := st.permitsInUse - 1 }
          return true
  if releasePermit then
    LeanIn.Task.Sync.Semaphore.release owner.permits noPush

private def reapEntries (entries : List (String × ExchangePhase))
    (records : Array TerminalRecord) :
    List (String × ExchangePhase) × Array TerminalRecord × Nat :=
  entries.foldr
    (fun entry acc =>
      match acc with
      | (kept, recs, count) =>
          match entry.2 with
          | .claimed =>
              let recs :=
                if recs.any (fun record => record.key == entry.1) then recs
                else recs.push { key := entry.1, outcome := .abandoned }
              (kept, recs, count + 1)
          | .committed => (entry :: kept, recs, count))
    ([], records, 0)

private def releaseMany (owner : Owner) : Nat → IO Unit
  | 0 => pure ()
  | n + 1 => do
      LeanIn.Task.Sync.Semaphore.release owner.permits noPush
      releaseMany owner n

/-- Record every still-claimed exchange as terminal `.abandoned`, release each of its permits
once, and return how many were reaped. A committed or already terminal exchange is untouched, so
a repeated call reaps zero and changes no record. -/
def reapAbandoned (owner : Owner) : IO Nat := do
  let reaped ← owner.state.atomically do
    let st ← get
    let (kept, recs, count) := reapEntries st.active st.records
    set { st with
      active := kept
      records := recs
      permitsInUse := st.permitsInUse - count
      abandonedReaps := st.abandonedReaps + count }
    return count
  releaseMany owner reaped
  pure reaped

/-- Snapshot the owner's counters. -/
def stats (owner : Owner) : IO Stats := do
  owner.state.atomically do
    let st ← get
    let claimed := st.active.foldl
      (fun n entry => match entry.2 with | .claimed => n + 1 | .committed => n) 0
    let committed := st.active.foldl
      (fun n entry => match entry.2 with | .claimed => n | .committed => n + 1) 0
    return { permitsInUse := st.permitsInUse
             claimed := claimed
             committed := committed
             producerEntries := st.producerEntries
             terminalRecordCount := st.records.size
             abandonedReaps := st.abandonedReaps
             duplicateClaimRefusals := st.duplicateClaimRefusals
             capacityRefusals := st.capacityRefusals }

/-- Snapshot the terminal records in the order they were recorded. -/
def records (owner : Owner) : IO (Array TerminalRecord) := do
  owner.state.atomically do
    return (← get).records

end Owner

end HandoffExperiment
