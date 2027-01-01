import Otel
import Std.Sync

/-!
# `LlmOtel.Queue`

A minimal bounded `Otel.ExportQueue` implementation over `Otel.ExportQueueStats` for the
adapter's terminal-emission tasks. The queue holds at most `capacity` accepted but unsettled
records (queued plus in flight), enqueues without blocking, and runs one background worker that
calls the supplied consumer with a batch of pending records.

Admission is mutex-protected: a full queue increments `overflowDrops` and returns `false`, and an
enqueue after shutdown increments `shutdownDrops` and returns `false`. A consumer exception is
contained by the worker and counted in `failedBatches` and `failedRecords` for the batch length.
`flush` waits until every record accepted before the call has settled and no batch is in flight;
`shutdown` is idempotent, drains accepted records and stops the worker. No disk or network I/O is
performed by this module.
-/

namespace LlmOtel

namespace Queue

open Otel

private structure QueueState (α : Type) where
  queue : Std.Queue α := Std.Queue.empty
  pending : Nat := 0
  accepted : Nat := 0
  settled : Nat := 0
  exportedRecords : Nat := 0
  failedRecords : Nat := 0
  failedBatches : Nat := 0
  overflowDrops : Nat := 0
  shutdownDrops : Nat := 0
  inFlightRecords : Nat := 0
  flushPending : Bool := false
  flushTarget : Nat := 0
  accepting : Bool := true
  shutdownRequested : Bool := false
  stopped : Bool := false
  workerStops : Nat := 0

private inductive WorkerStep (α : Type) where
  | wait
  | export (batch : List α)
  | finish

private def takeBatch {α : Type} (st : QueueState α) : List α × QueueState α :=
  let (batch, rest) := Id.run do
    let mut q := st.queue
    let mut acc : List α := []
    let mut going := true
    while going do
      match Std.Queue.dequeue? q with
      | some (x, q') =>
          acc := x :: acc
          q := q'
      | none => going := false
    pure (acc.reverse, q)
  (batch, { st with
    queue := rest
    pending := 0
    inFlightRecords := batch.length })

private partial def workerLoop {α : Type} (consume : List α → IO Unit)
    (state : Std.Mutex (QueueState α)) (cond : Std.Condvar) : IO Unit := do
  let mut finished := false
  while !finished do
    let step ← state.atomically do
      let st ← get
      if Std.Queue.isEmpty st.queue then
        if st.shutdownRequested then
          set { st with
            stopped := true
            workerStops := st.workerStops + 1 }
          pure (WorkerStep.finish : WorkerStep α)
        else
          cond.wait state.mutex
          pure (WorkerStep.wait : WorkerStep α)
      else
        let (batch, st') := takeBatch st
        set st'
        pure (WorkerStep.export batch : WorkerStep α)
    match step with
    | .wait => pure ()
    | .finish =>
        finished := true
        cond.notifyAll
    | .export batch =>
        let ok : Bool ← try
            consume batch
            pure true
          catch _ =>
            pure false
        state.atomically do
          let st ← get
          let settled := st.settled + batch.length
          let st :=
            if ok then
              { st with
                exportedRecords := st.exportedRecords + batch.length
                settled := settled
                inFlightRecords := 0 }
            else
              { st with
                failedBatches := st.failedBatches + 1
                failedRecords := st.failedRecords + batch.length
                settled := settled
                inFlightRecords := 0 }
          let st :=
            if st.flushPending && settled >= st.flushTarget then
              { st with flushPending := false }
            else st
          set st
        cond.notifyAll

private def enqueueRecord {α : Type} (capacity : Nat)
    (state : Std.Mutex (QueueState α)) (cond : Std.Condvar) (record : α) : IO Bool := do
  let accepted ← state.atomically do
    let st ← get
    if !st.accepting then
      set { st with shutdownDrops := st.shutdownDrops + 1 }
      pure false
    else if st.pending + st.inFlightRecords >= capacity then
      set { st with overflowDrops := st.overflowDrops + 1 }
      pure false
    else
      set { st with
        queue := Std.Queue.enqueue record st.queue
        pending := st.pending + 1
        accepted := st.accepted + 1 }
      pure true
  if accepted then cond.notifyAll
  pure accepted

private def flushQueue {α : Type} (state : Std.Mutex (QueueState α))
    (cond : Std.Condvar) : IO Unit := do
  let target ← state.atomically do pure (← get).accepted
  let mut done := false
  while !done do
    done ← state.atomically do
      let st ← get
      if st.settled >= target && st.inFlightRecords == 0 then
        pure true
      else
        set { st with
          flushPending := true
          flushTarget := max st.flushTarget target }
        pure false
    if !done then
      cond.notifyAll
      state.atomically do
        let st ← get
        if !(st.settled >= target && st.inFlightRecords == 0) then
          cond.wait state.mutex

private def shutdownQueue {α : Type} (state : Std.Mutex (QueueState α))
    (cond : Std.Condvar) : IO Unit := do
  state.atomically do
    let st ← get
    if st.accepting || !st.shutdownRequested then
      set { st with accepting := false, shutdownRequested := true }
  cond.notifyAll
  let mut done := false
  while !done do
    done ← state.atomically do
      let st ← get
      if st.stopped then
        pure true
      else
        cond.wait state.mutex
        pure false

private def snapshot {α : Type} (state : Std.Mutex (QueueState α)) :
    IO Otel.ExportQueueStats := do
  state.atomically do
    let st ← get
    pure {
      accepted := st.accepted
      exportedRecords := st.exportedRecords
      failedRecords := st.failedRecords
      failedBatches := st.failedBatches
      overflowDrops := st.overflowDrops
      shutdownDrops := st.shutdownDrops
      pendingRecords := st.pending
      inFlightRecords := st.inFlightRecords
      flushPending := st.flushPending
      shutdownRequested := st.shutdownRequested
      stopped := st.stopped
      workerStops := st.workerStops }

/-- Create a bounded asynchronous export queue with a nonzero capacity and one background
worker. Admission accepts at most `capacity` unsettled records, dropping further enqueues
without blocking and counting `overflowDrops`; after `shutdown` enqueues are refused and counted
in `shutdownDrops`. The worker consumes batches of pending records with `consume`, containing any
exception it raises and counting the failed batch and records. -/
def boundedExportQueue {α : Type} (capacity : Nat) (consume : List α → IO Unit) :
    IO (Otel.ExportQueue α) := do
  if capacity == 0 then
    throw (IO.userError "queue capacity must be nonzero")
  let state ← Std.Mutex.new ({} : QueueState α)
  let cond ← Std.Condvar.new
  let _ ← IO.asTask (workerLoop consume state cond) Task.Priority.dedicated
  pure {
    enqueue := fun record => enqueueRecord capacity state cond record
    flush := flushQueue state cond
    shutdown := shutdownQueue state cond
    stats := snapshot state }

end Queue

end LlmOtel
