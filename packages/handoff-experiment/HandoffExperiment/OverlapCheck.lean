import Http
import Http.Server
import HttpServerLeanin
import HandoffExperiment
import HandoffExperiment.Owner
import HandoffExperiment.Server
import HandoffExperiment.Upstream
import HandoffExperiment.Wire
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Io
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import LeanIn.Task.Sync
import Std.Sync.Mutex

namespace HandoffExperiment.OverlapCheck

open Http
open Http.Server
open HttpServerLeanin
open HandoffExperiment

/-- Print one structured observable line. -/
def emit (name value : String) : IO Unit :=
  IO.println s!"{name}={value}"

def outcomeText : TerminalOutcome → String
  | .completed => "completed"
  | .failed detail => "failed:" ++ detail
  | .abandoned => "abandoned"

def portOfAddress (address : Std.Net.SocketAddress) : Nat :=
  match address with
  | .v4 bound => bound.port.toNat
  | .v6 bound => bound.port.toNat

/-- Poll for a file written by the peer process. The polling thread is the check's own IO thread,
never a pinned owner lane. -/
def waitForFile (path : String) : Nat → IO Bool
  | 0 => System.FilePath.pathExists path
  | n + 1 => do
      if ← System.FilePath.pathExists path then
        pure true
      else do
        IO.sleep 5
        waitForFile path n

/-- Poll for an observable owner state transition. This loop runs on the check's own IO thread,
never on a pinned owner lane. -/
def waitForCondition (condition : IO Bool) : Nat → IO Bool
  | 0 => condition
  | n + 1 => do
      if ← condition then
        pure true
      else do
        IO.sleep 5
        waitForCondition condition n

def markFailure (failed : IO.Ref (Array String)) (name : String) (condition : Bool) :
    IO Unit := do
  if !condition then
    failed.modify fun names => names.push name

/-- Route startup handshake: the announce callback publishes the bound address, and a task
settles the announcement if the route ends before publishing. -/
structure Announce where
  state : Std.Mutex (Option (Except IO.Error Std.Net.SocketAddress))
  cv : Std.Condvar

def Announce.new : IO Announce := do
  let state ← Std.Mutex.new (none : Option (Except IO.Error Std.Net.SocketAddress))
  let cv ← Std.Condvar.new
  pure { state := state, cv := cv }

def Announce.publish (announce : Announce) (address : Std.Net.SocketAddress) : IO Unit := do
  announce.state.atomically do
    if (← get).isNone then
      set (some (Except.ok address) : Option (Except IO.Error Std.Net.SocketAddress))
    announce.cv.notifyAll

def Announce.fail (announce : Announce) (error : IO.Error) : IO Unit := do
  announce.state.atomically do
    if (← get).isNone then
      set (some (Except.error error) : Option (Except IO.Error Std.Net.SocketAddress))
    announce.cv.notifyAll

def Announce.earlyCompletionError : IO.Error :=
  .userError "the route terminated before publishing its bound address"

def Announce.watch (announce : Announce)
    (server : Task (Except IO.Error (Except IO.Error Unit))) : IO Unit := do
  let _ ← IO.asTask (do
      match ← IO.wait server with
      | .ok (.ok ()) => Announce.fail announce Announce.earlyCompletionError
      | .ok (.error routeError) => Announce.fail announce routeError
      | .error error => Announce.fail announce error)
    Task.Priority.dedicated
  pure ()

def Announce.wait (announce : Announce) : IO (Except IO.Error Std.Net.SocketAddress) :=
  announce.state.atomicallyOnce announce.cv
    (pred := do return (← get).isSome)
    (k := do
      match ← get with
      | some outcome => return outcome
      | none =>
          return (Except.error (.userError "the route startup wait woke without a state")))

/-- Per-server wiring for the two-overlap check: two target-routed claim keys, two ready markers,
two one-shot async release gates, and the record-and-reap body-failure callback. -/
structure OverlapContext where
  /-- The exchange owner shared by the handler and the body-failure callback. -/
  owner : Owner
  /-- The in-process upstream response head and deterministic chunks. -/
  upstream : Upstream.Stub
  /-- The async release gate for the `/a` request. -/
  gateA : LeanIn.Task.Sync.Channel Unit
  /-- The async release gate for the `/b` request. -/
  gateB : LeanIn.Task.Sync.Channel Unit
  /-- The ready marker written once `/a` has claimed `exchange-a`. -/
  readyAPath : String
  /-- The ready marker written once `/b` has claimed `exchange-b`. -/
  readyBPath : String
  /-- How many times the route invoked the handler. -/
  handlerRuns : IO.Ref Nat
  /-- How many times a producer body ran. -/
  producerRuns : IO.Ref Nat
  /-- Errors reported to the route's body-failure callback. -/
  failures : Std.Mutex (Array String)

/-- Create a wiring value with two capacity-one release gates that start closed. -/
def OverlapContext.new (owner : Owner) (upstream : Upstream.Stub)
    (readyAPath readyBPath : String) : IO OverlapContext := do
  let gateA ← LeanIn.Task.Sync.Channel.new Unit 1
  let gateB ← LeanIn.Task.Sync.Channel.new Unit 1
  let handlerRuns ← IO.mkRef (0 : Nat)
  let producerRuns ← IO.mkRef (0 : Nat)
  let failures ← Std.Mutex.new (#[] : Array String)
  pure { owner := owner, upstream := upstream, gateA := gateA, gateB := gateB
         readyAPath := readyAPath, readyBPath := readyBPath
         handlerRuns := handlerRuns, producerRuns := producerRuns, failures := failures }

/-- The handler routes `/a` and `/b` to `exchange-a` and `exchange-b`, claims the key, publishes
its ready marker, awaits its async release gate, and returns the stub's streaming plan with a
producer wrapped in the shared owner transitions. -/
def OverlapContext.handler (ctx : OverlapContext) : PinnedResponsePlanHandler Unit :=
  fun () request => do
    LeanIn.Runtime.Pinned.liftIO (ctx.handlerRuns.modify fun n => n + 1)
    if request.head.method != .get then
      throw (.userError s!"expected a GET request, got {Http.Method.toString request.head.method}")
    match ← request.body.next with
    | .end => pure ()
    | _ => throw (.userError "expected a bodyless request")
    let (key, gate, readyPath) ←
      match request.head.target with
      | "/a" => pure ("exchange-a", ctx.gateA, ctx.readyAPath)
      | "/b" => pure ("exchange-b", ctx.gateB, ctx.readyBPath)
      | other => throw (.userError s!"unexpected request target: {other}")
    match ← LeanIn.Runtime.Pinned.liftIO (Owner.claim ctx.owner key) with
    | none => throw (.userError s!"the exchange owner refused the claim for {key}")
    | some exchange => do
        LeanIn.Runtime.Pinned.liftIO (IO.FS.writeFile readyPath "ready")
        match ← LeanIn.Runtime.Pinned.awaitTask
            (LeanIn.Task.Sync.Channel.recv gate) with
        | .value _ => pure ()
        | .closed => pure ()
        | .empty => throw (.userError "the release gate reported empty")
        let producer := wrapProducer ctx.owner exchange
          (ctx.producerRuns.modify fun n => n + 1)
          (fun sink => writeChunks sink ctx.upstream.chunks.toList)
        pure (.streaming ctx.upstream.head { trailers := #[], produce := producer })

/-- Record the route's contained failure and reap every still-claimed exchange through the shared
sweep. Runs on the connection owner lane and awaits nothing. -/
def OverlapContext.onBodyFailure (ctx : OverlapContext) : IO.Error → IO Unit :=
  fun error => do
    ctx.failures.atomically do
      set ((← get).push (describeError error))
    let _ ← Owner.reapAbandoned ctx.owner
    pure ()

/-- Snapshot the errors reported to the body-failure callback. -/
def OverlapContext.failureRecords (ctx : OverlapContext) : IO (Array String) :=
  ctx.failures.atomically do
    pure (← get)

/-- Strict parse summary for the released `/b` connection's response bytes. -/
structure CaptureReport where
  parse : String
  status : Nat := 0
  transferEncoding : String := ""
  decoded : ByteArray := ByteArray.empty
  decodedSize : Nat := 0
  trailersCount : Nat := 0
  trailingSize : Nat := 0
  terminalChunk : Bool := false
  detail : String := ""

def analyze (wire : ByteArray) : CaptureReport :=
  match HandoffExperiment.Wire.parse wire with
  | .error reason =>
      { parse := "error", detail := reason }
  | .ok parsed =>
      let values := HandoffExperiment.Wire.headerValues parsed.head.headers "transfer-encoding"
      let teText := if values.isEmpty then "" else String.intercalate "," values.toList
      match parsed.result with
      | .complete decoded trailers trailing =>
          { parse := "complete", status := parsed.head.status,
            transferEncoding := teText, decoded := decoded, decodedSize := decoded.size,
            trailersCount := trailers.size, trailingSize := trailing.size,
            terminalChunk := true }
      | .incomplete decoded reason =>
          { parse := "incomplete", status := parsed.head.status,
            transferEncoding := teText, decoded := decoded, decodedSize := decoded.size,
            terminalChunk := false, detail := reason }
      | .nonChunked framing body =>
          { parse := "non_chunked", status := parsed.head.status,
            transferEncoding := teText, decoded := body, decodedSize := body.size,
            terminalChunk := false, detail := reprStr framing }
      | .malformed reason =>
          { parse := "malformed", status := parsed.head.status,
            transferEncoding := teText, detail := reason }

def emitCapture (label : String) (capture : CaptureReport) : IO Unit := do
  emit (label ++ "_parse") capture.parse
  emit (label ++ "_status") (toString capture.status)
  emit (label ++ "_transfer_encoding")
    (if capture.transferEncoding.isEmpty then "none" else capture.transferEncoding)
  emit (label ++ "_decoded_size") (toString capture.decodedSize)
  emit (label ++ "_trailers_count") (toString capture.trailersCount)
  emit (label ++ "_trailing_size") (toString capture.trailingSize)
  emit (label ++ "_terminal_chunk") (toString capture.terminalChunk)
  if capture.detail.isEmpty then
    pure ()
  else
    emit (label ++ "_detail") capture.detail

def recordCount (records : Array TerminalRecord) (key : String) : Nat :=
  records.foldl (fun count record => if record.key == key then count + 1 else count) 0

def hasAbandonedRecord (records : Array TerminalRecord) (key : String) : Bool :=
  records.any fun record => record.key == key && record.outcome == .abandoned

def run (peerScript : String) : IO UInt32 := do
  IO.FS.withTempDir fun dir => do
    let readyAPath := dir.toString ++ "/ready-a"
    let readyBPath := dir.toString ++ "/ready-b"
    let resetPath := dir.toString ++ "/reset-a"
    let releaseBPath := dir.toString ++ "/release-b"
    let captureBPath := dir.toString ++ "/capture-b"
    let owner ← Owner.new 2
    let upstream ← Upstream.Stub.make
      (chunks := #["bravo1".toUTF8, "bravo2".toUTF8])
    let ctx ← OverlapContext.new owner upstream readyAPath readyBPath
    let executor : LeanIn.Runtime.Executor 256 ←
      LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
    let announce ← Announce.new
    let server ← IO.asTask (do
        let (_carriers, outcome) ←
          HttpServerLeanin.serveH1CarrierGroupPinnedStreamingSink executor () 2
            (LeanIn.Runtime.loopback 0) (OverlapContext.handler ctx)
            (count? := some 2) (forceHandoff := true)
            (announce := fun address _ => Announce.publish announce address)
            (onBodyFailure := OverlapContext.onBodyFailure ctx)
        pure outcome)
      Task.Priority.dedicated
    Announce.watch announce server
    let failed ← IO.mkRef (#[] : Array String)
    match ← Announce.wait announce with
    | .error error => do
        emit "route_startup" "error"
        emit "error" (describeError error)
        emit "check_passed" "false"
        try executor.stop catch _ => pure ()
        let _ ← IO.wait server
        LeanIn.Runtime.Io.stop
        pure 1
    | .ok address => do
        let port := portOfAddress address
        let spawned ← try
            let child ← IO.Process.spawn
              { cmd := "bun"
                args := #[peerScript, toString port, readyAPath, readyBPath, resetPath,
                  releaseBPath, captureBPath]
                stdout := .inherit
                stderr := .inherit }
            pure (some child)
          catch error =>
            emit "peer_spawn_error" (describeError error)
            pure none
        match spawned with
        | none => do
            emit "check_passed" "false"
            LeanIn.Task.Sync.Channel.close ctx.gateA
            LeanIn.Task.Sync.Channel.close ctx.gateB
            try executor.stop catch _ => pure ()
            let _ ← IO.wait server
            LeanIn.Runtime.Io.stop
            pure 1
        | some child => do
            let resetObserved ← waitForFile resetPath 2000
            let readyAObserved ← System.FilePath.pathExists readyAPath
            let readyBObserved ← System.FilePath.pathExists readyBPath
            let statsBefore ← Owner.stats owner
            let recordsBefore ← Owner.records owner
            let handlerRunsBefore ← ctx.handlerRuns.get
            let producerRunsBefore ← ctx.producerRuns.get
            emit "ready_a_observed" (toString readyAObserved)
            emit "ready_b_observed" (toString readyBObserved)
            emit "reset_a_observed" (toString resetObserved)
            emit "pre_failure_handler_runs" (toString handlerRunsBefore)
            emit "pre_failure_active_claimed" (toString statsBefore.claimed)
            emit "pre_failure_active_committed" (toString statsBefore.committed)
            emit "pre_failure_permits_in_use" (toString statsBefore.permitsInUse)
            emit "pre_failure_terminal_record_count" (toString recordsBefore.size)
            emit "pre_failure_producer_entries" (toString statsBefore.producerEntries)
            emit "pre_failure_producer_runs" (toString producerRunsBefore)
            emit "pre_failure_abandoned_reaps" (toString statsBefore.abandonedReaps)
            markFailure failed "ready_a_observed" readyAObserved
            markFailure failed "ready_b_observed" readyBObserved
            markFailure failed "reset_a_observed" resetObserved
            markFailure failed "pre_failure_handler_runs_two" (handlerRunsBefore == 2)
            markFailure failed "pre_failure_both_claims_active"
              (statsBefore.claimed == 2 && statsBefore.committed == 0)
            markFailure failed "pre_failure_permits_in_use_two"
              (statsBefore.permitsInUse == 2)
            markFailure failed "pre_failure_no_terminal_record"
              (recordsBefore.size == 0)
            markFailure failed "pre_failure_no_producer_entry"
              (statsBefore.producerEntries == 0 && producerRunsBefore == 0)
            markFailure failed "pre_failure_no_sweep"
              (statsBefore.abandonedReaps == 0)

            -- Open only A's release gate: its reset connection fails the head write and the
            -- shared body-failure callback reaps every claimed exchange.
            LeanIn.Task.Sync.Channel.close ctx.gateA
            let sweepObserved ← waitForCondition (do
                let failures ← OverlapContext.failureRecords ctx
                let stats ← Owner.stats owner
                pure (!failures.isEmpty && stats.abandonedReaps >= 2 && stats.claimed == 0)) 2000
            let statsSwept ← Owner.stats owner
            let recordsSwept ← Owner.records owner
            let failuresSwept ← OverlapContext.failureRecords ctx
            let handlerRunsSwept ← ctx.handlerRuns.get
            let producerRunsSwept ← ctx.producerRuns.get
            let countA := recordCount recordsSwept "exchange-a"
            let countB := recordCount recordsSwept "exchange-b"
            let abandonedA := hasAbandonedRecord recordsSwept "exchange-a"
            let abandonedB := hasAbandonedRecord recordsSwept "exchange-b"
            emit "sweep_observed_before_b_release" (toString sweepObserved)
            emit "on_body_failure_count" (toString failuresSwept.size)
            emit "handler_runs" (toString handlerRunsSwept)
            emit "producer_entries" (toString statsSwept.producerEntries)
            emit "producer_runs" (toString producerRunsSwept)
            emit "terminal_record_count" (toString recordsSwept.size)
            emit "terminal_record_keys"
              (String.intercalate "," (recordsSwept.toList.map fun record => record.key))
            emit "terminal_record_outcomes"
              (String.intercalate ","
                (recordsSwept.toList.map fun record => outcomeText record.outcome))
            emit "terminal_record_exchange_a_count" (toString countA)
            emit "terminal_record_exchange_b_count" (toString countB)
            emit "terminal_record_exchange_a_abandoned" (toString abandonedA)
            emit "terminal_record_exchange_b_abandoned" (toString abandonedB)
            emit "active_claimed" (toString statsSwept.claimed)
            emit "active_committed" (toString statsSwept.committed)
            emit "permits_in_use" (toString statsSwept.permitsInUse)
            emit "abandoned_reaps" (toString statsSwept.abandonedReaps)
            markFailure failed "sweep_observed_before_b_release" sweepObserved
            markFailure failed "on_body_failure_once" (failuresSwept.size == 1)
            markFailure failed "handler_runs_two" (handlerRunsSwept == 2)
            markFailure failed "producer_entries_zero" (statsSwept.producerEntries == 0)
            markFailure failed "producer_runs_zero" (producerRunsSwept == 0)
            markFailure failed "terminal_record_count_two" (recordsSwept.size == 2)
            markFailure failed "terminal_record_exchange_a_abandoned_once"
              (countA == 1 && abandonedA)
            markFailure failed "terminal_record_exchange_b_abandoned_once"
              (countB == 1 && abandonedB)
            markFailure failed "active_claimed_zero" (statsSwept.claimed == 0)
            markFailure failed "active_committed_zero" (statsSwept.committed == 0)
            markFailure failed "permits_in_use_zero" (statsSwept.permitsInUse == 0)
            markFailure failed "abandoned_reaps_two" (statsSwept.abandonedReaps == 2)

            -- Release B only after the shared sweep has reaped both claims. B's producer cannot
            -- enter its already-abandoned exchange; the route auto-ends an empty chunked body.
            LeanIn.Task.Sync.Channel.close ctx.gateB
            let releaseWritten ← try
                IO.FS.writeFile releaseBPath "release"
                pure true
              catch error =>
                emit "release_write_error" (describeError error)
                pure false
            let peerExit ← child.wait
            let served : Except IO.Error Unit ← match ← IO.wait server with
              | .ok outcome => pure outcome
              | .error error => pure (.error error)
            try executor.stop catch _ => pure ()
            let routeOk := match served with | .ok () => true | .error _ => false
            let routeText :=
              match served with
              | .ok () => "ok"
              | .error error => "error:" ++ describeError error
            let captureRead ← try
                let bytes ← IO.FS.readBinFile captureBPath
                pure (some bytes)
              catch _ => pure none
            let capture := match captureRead with
              | some bytes => analyze bytes
              | none => { parse := "missing" }
            emit "release_observed" (toString releaseWritten)
            emit "peer_exit" (toString peerExit)
            emit "route_outcome" routeText
            emit "b_capture_read" (toString captureRead.isSome)
            emitCapture "b" capture
            markFailure failed "release_observed" releaseWritten
            markFailure failed "peer_exit_zero" (peerExit == 0)
            markFailure failed "route_outcome_ok" routeOk
            markFailure failed "b_capture_read" captureRead.isSome
            markFailure failed "b_parse_complete" (capture.parse == "complete")
            markFailure failed "b_status_200" (capture.status == 200)
            markFailure failed "b_transfer_encoding_chunked"
              (capture.transferEncoding.trimAscii.toString.toLower == "chunked")
            markFailure failed "b_decoded_empty" (capture.decodedSize == 0)
            markFailure failed "b_trailers_empty" (capture.trailersCount == 0)
            markFailure failed "b_trailing_empty" (capture.trailingSize == 0)
            markFailure failed "b_terminal_chunk" capture.terminalChunk

            let secondReap ← Owner.reapAbandoned owner
            let recordsAfterSecond ← Owner.records owner
            let statsAfterSecond ← Owner.stats owner
            emit "second_reap_count" (toString secondReap)
            emit "terminal_record_count_after_second_reap"
              (toString recordsAfterSecond.size)
            emit "abandoned_reaps_after_second_reap"
              (toString statsAfterSecond.abandonedReaps)
            emit "final_active_claimed" (toString statsAfterSecond.claimed)
            emit "final_permits_in_use" (toString statsAfterSecond.permitsInUse)
            markFailure failed "second_reap_zero" (secondReap == 0)
            markFailure failed "record_count_stable_after_second_reap"
              (recordsAfterSecond.size == 2)
            markFailure failed "abandoned_reaps_stable_after_second_reap"
              (statsAfterSecond.abandonedReaps == 2)
            markFailure failed "final_active_claimed_zero"
              (statsAfterSecond.claimed == 0)
            markFailure failed "final_permits_in_use_zero"
              (statsAfterSecond.permitsInUse == 0)

            let failedNames ← failed.get
            emit "failed_assertions" (toString failedNames.size)
            for name in failedNames do
              IO.eprintln s!"failed assertion: {name}"
            emit "check_passed" (toString failedNames.isEmpty)
            LeanIn.Runtime.Io.stop
            pure (if failedNames.isEmpty then 0 else 1)

def main (args : List String) : IO UInt32 := do
  let peerScript : String :=
    match args with
    | [script] => script
    | _ => "../../tests/handoff/peer-overlap.bun.js"
  if !(← System.FilePath.pathExists peerScript) then do
    IO.eprintln s!"peer script not found: {peerScript}"
    pure 2
  else
    run peerScript

end HandoffExperiment.OverlapCheck

def main (args : List String) : IO UInt32 := HandoffExperiment.OverlapCheck.main args
