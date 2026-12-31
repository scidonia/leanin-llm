import HandoffExperiment
import HandoffExperiment.Owner
import HandoffExperiment.Server
import HandoffExperiment.Upstream
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Io
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import LeanIn.Task.Sync
import Std.Sync.Mutex

namespace HandoffExperiment.Check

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

def markFailure (failed : IO.Ref (Array String)) (name : String) (condition : Bool) : IO Unit := do
  if !condition then
    failed.modify fun names => names.push name

def run (peerScript : String) : IO UInt32 := do
  IO.FS.withTempDir fun dir => do
    let readyPath := dir.toString ++ "/ready"
    let releasePath := dir.toString ++ "/release"
    let owner ← Owner.new 1
    let upstream ← Upstream.Stub.make
    let ctx ← ExperimentContext.new owner upstream readyPath
    let executor : LeanIn.Runtime.Executor 256 ←
      LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
    let announce ← Announce.new
    let server ← IO.asTask (do
        let (_carriers, outcome) ←
          HttpServerLeanin.serveH1CarrierGroupPinnedStreamingSink executor () 1
            (LeanIn.Runtime.loopback 0) (ExperimentContext.handler ctx)
            (count? := some 1) (forceHandoff := true)
            (announce := fun address _ => Announce.publish announce address)
            (onBodyFailure := ExperimentContext.onBodyFailure ctx)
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
                args := #[peerScript, toString port, readyPath, releasePath]
                stdout := .inherit
                stderr := .inherit }
            pure (some child)
          catch error =>
            emit "peer_spawn_error" (describeError error)
            pure none
        match spawned with
        | none => do
            emit "check_passed" "false"
            LeanIn.Task.Sync.Channel.close ctx.gate
            try executor.stop catch _ => pure ()
            let _ ← IO.wait server
            LeanIn.Runtime.Io.stop
            pure 1
        | some child => do
            let released ← waitForFile releasePath 2000
            if !released then
              try child.kill catch _ => pure ()
            LeanIn.Task.Sync.Channel.close ctx.gate
            let served : Except IO.Error Unit ← match ← IO.wait server with
              | .ok outcome => pure outcome
              | .error error => pure (.error error)
            let peerExit ← child.wait
            try executor.stop catch _ => pure ()
            let failureRecords ← ExperimentContext.failureRecords ctx
            let handlerRuns ← ctx.handlerRuns.get
            let producerRuns ← ctx.producerRuns.get
            let stats0 ← Owner.stats owner
            let records0 ← Owner.records owner
            let routeOk := match served with | .ok () => true | .error _ => false
            let routeText :=
              match served with
              | .ok () => "ok"
              | .error error => "error:" ++ describeError error
            let firstRecord? := records0[0]?
            emit "route_outcome" routeText
            emit "peer_exit" (toString peerExit)
            emit "release_observed" (toString released)
            emit "handler_runs" (toString handlerRuns)
            emit "on_body_failure_count" (toString failureRecords.size)
            emit "producer_entries" (toString stats0.producerEntries)
            emit "producer_runs" (toString producerRuns)
            emit "terminal_record_count" (toString records0.size)
            emit "terminal_record_key"
              (match firstRecord? with | some record => record.key | none => "none")
            emit "terminal_record_outcome"
              (match firstRecord? with
               | some record => outcomeText record.outcome
               | none => "none")
            emit "active_claimed" (toString stats0.claimed)
            emit "active_committed" (toString stats0.committed)
            emit "permits_in_use" (toString stats0.permitsInUse)
            emit "abandoned_reaps" (toString stats0.abandonedReaps)
            markFailure failed "release_observed" released
            markFailure failed "peer_exit_zero" (peerExit == 0)
            markFailure failed "route_outcome_ok" routeOk
            markFailure failed "handler_runs_one" (handlerRuns == 1)
            markFailure failed "on_body_failure_once" (failureRecords.size == 1)
            markFailure failed "producer_entries_zero" (stats0.producerEntries == 0)
            markFailure failed "producer_runs_zero" (producerRuns == 0)
            markFailure failed "terminal_record_one" (records0.size == 1)
            markFailure failed "terminal_record_abandoned"
              (match firstRecord? with
               | some record => record.key == "exchange-0" && record.outcome == .abandoned
               | none => false)
            markFailure failed "active_claimed_zero" (stats0.claimed == 0)
            markFailure failed "active_committed_zero" (stats0.committed == 0)
            markFailure failed "permits_in_use_zero" (stats0.permitsInUse == 0)
            markFailure failed "abandoned_reaps_one" (stats0.abandonedReaps == 1)
            let secondReap ← Owner.reapAbandoned owner
            let recordsAfterSecond ← Owner.records owner
            let statsAfterSecond ← Owner.stats owner
            emit "second_reap_count" (toString secondReap)
            emit "terminal_record_count_after_second_reap"
              (toString recordsAfterSecond.size)
            emit "abandoned_reaps_after_second_reap"
              (toString statsAfterSecond.abandonedReaps)
            markFailure failed "second_reap_zero" (secondReap == 0)
            markFailure failed "record_count_stable_after_second_reap"
              (recordsAfterSecond.size == 1)
            markFailure failed "abandoned_reaps_stable_after_second_reap"
              (statsAfterSecond.abandonedReaps == 1)
            let fresh? ← Owner.claim owner "fresh-1"
            emit "fresh_claim_succeeded" (toString fresh?.isSome)
            markFailure failed "fresh_claim_succeeds_at_capacity_one" fresh?.isSome
            match fresh? with
            | none => pure ()
            | some fresh => do
                let duplicate? ← Owner.claim owner "fresh-1"
                let statsWithFresh ← Owner.stats owner
                let recordsWithFresh ← Owner.records owner
                emit "duplicate_claim_refused" (toString duplicate?.isNone)
                emit "permits_in_use_while_fresh_claimed"
                  (toString statsWithFresh.permitsInUse)
                emit "terminal_record_count_while_fresh_claimed"
                  (toString recordsWithFresh.size)
                markFailure failed "duplicate_claim_refused" duplicate?.isNone
                markFailure failed "duplicate_claim_consumes_no_permit"
                  (statsWithFresh.permitsInUse == 1)
                markFailure failed "duplicate_claim_adds_no_record"
                  (recordsWithFresh.size == 1)
                let capacity? ← Owner.claim owner "fresh-2"
                let statsAtCapacity ← Owner.stats owner
                let recordsAtCapacity ← Owner.records owner
                emit "capacity_claim_refused" (toString capacity?.isNone)
                emit "permits_in_use_after_capacity_refusal"
                  (toString statsAtCapacity.permitsInUse)
                emit "terminal_record_count_after_capacity_refusal"
                  (toString recordsAtCapacity.size)
                markFailure failed "capacity_claim_refused" capacity?.isNone
                markFailure failed "capacity_refusal_consumes_no_permit"
                  (statsAtCapacity.permitsInUse == 1)
                markFailure failed "capacity_refusal_adds_no_record"
                  (recordsAtCapacity.size == 1)
                let duplicateTerminal? ← Owner.claim owner "exchange-0"
                emit "terminal_duplicate_claim_refused"
                  (toString duplicateTerminal?.isNone)
                markFailure failed "terminal_duplicate_claim_refused"
                  duplicateTerminal?.isNone
                Owner.finish owner fresh .completed
                let statsFinal ← Owner.stats owner
                let recordsFinal ← Owner.records owner
                let freshCompleted :=
                  recordsFinal.any fun record =>
                    record.key == "fresh-1" && record.outcome == .completed
                emit "final_permits_in_use" (toString statsFinal.permitsInUse)
                emit "final_terminal_record_count" (toString recordsFinal.size)
                emit "duplicate_claim_refusals"
                  (toString statsFinal.duplicateClaimRefusals)
                emit "capacity_refusals" (toString statsFinal.capacityRefusals)
                markFailure failed "final_permits_in_use_zero"
                  (statsFinal.permitsInUse == 0)
                markFailure failed "final_terminal_record_count_two"
                  (recordsFinal.size == 2)
                markFailure failed "fresh_exchange_completed_record" freshCompleted
                markFailure failed "duplicate_claim_refusals_two"
                  (statsFinal.duplicateClaimRefusals == 2)
                markFailure failed "capacity_refusals_one"
                  (statsFinal.capacityRefusals == 1)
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
    | _ => "../../tests/handoff/peer-reset.bun.js"
  if !(← System.FilePath.pathExists peerScript) then do
    IO.eprintln s!"peer script not found: {peerScript}"
    pure 2
  else
    run peerScript

end HandoffExperiment.Check

def main (args : List String) : IO UInt32 := HandoffExperiment.Check.main args
