import Llm

open Llm.Error
open Llm.Limits
open Llm.Lifecycle

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

/-- Call cleanupOnce twice on a not-yet-cleaned state and return the state after the first
cleanup. The first call must perform the cleanup and the second must be a no-op. -/
def cleanupFirst (label : String) (input : AttemptState) : IO AttemptState := do
  ensure (!input.cleanedUp) s!"{label}: fixture state already cleanedUp"
  let first := input.cleanupOnce
  ensure first.performed s!"{label}: first cleanup performed was false"
  ensure (first.state.cleanedUp == true) s!"{label}: first cleanup did not set cleanedUp"
  ensure (first.state.phase == input.phase)
    s!"{label}: first cleanup changed phase from {repr input.phase} to {repr first.state.phase}"
  ensure (first.state.outcome? == input.outcome?)
    s!"{label}: first cleanup changed outcome? from {repr input.outcome?} to {repr first.state.outcome?}"
  let second := first.state.cleanupOnce
  ensure (!second.performed) s!"{label}: second cleanup performed was true"
  ensure (second.state == first.state) s!"{label}: second cleanup changed the state"
  ensure (second.state.phase == input.phase) s!"{label}: second cleanup changed phase"
  ensure (second.state.outcome? == input.outcome?) s!"{label}: second cleanup changed outcome?"
  pure first.state

/-- Call cleanupOnce on an already-cleaned state and require a no-op. -/
def expectCleanedNoOp (label : String) (input : AttemptState) : IO Unit := do
  ensure input.cleanedUp s!"{label}: fixture state is not cleanedUp"
  let result := input.cleanupOnce
  ensure (!result.performed) s!"{label}: cleanup performed a second time"
  ensure (result.state == input) s!"{label}: cleanup changed the cleaned state"

def main : IO Unit := do
  -- Finish then cleanup: cleanup after finish never changes the terminal outcome.
  let observing : AttemptState := { phase := .observing, cleanedUp := false }
  let finished := observing.finish .success
  ensure finished.accepted "finish .success: accepted was false"
  ensure (finished.outcome == .success)
    s!"finish .success: outcome {repr finished.outcome} differs"
  ensure (finished.state.phase == .terminal .success)
    s!"finish .success: phase {repr finished.state.phase} differs"
  ensure (!finished.state.cleanedUp) "finish .success: cleanedUp was set by finish"
  let cleanupAfterFinish := finished.state.cleanupOnce
  ensure cleanupAfterFinish.performed "finish-then-cleanup: first cleanup performed was false"
  ensure (cleanupAfterFinish.state.cleanedUp == true)
    "finish-then-cleanup: cleanup did not set cleanedUp"
  ensure (cleanupAfterFinish.state.phase == finished.state.phase)
    "finish-then-cleanup: cleanup changed the terminal phase"
  ensure (cleanupAfterFinish.state.outcome? == finished.state.outcome?)
    "finish-then-cleanup: cleanup changed outcome?"
  ensure (cleanupAfterFinish.state.outcome? == some .success)
    s!"finish-then-cleanup: outcome {repr cleanupAfterFinish.state.outcome?} differs"
  let cleanupAfterFinishAgain := cleanupAfterFinish.state.cleanupOnce
  ensure (!cleanupAfterFinishAgain.performed)
    "finish-then-cleanup: second cleanup performed was true"
  ensure (cleanupAfterFinishAgain.state == cleanupAfterFinish.state)
    "finish-then-cleanup: second cleanup changed the state"
  expectCleanedNoOp "finish-then-cleanup" cleanupAfterFinish.state
  let lateAfterFinishCleanup := cleanupAfterFinish.state.finish .truncated
  ensure (!lateAfterFinishCleanup.accepted)
    "finish-then-cleanup: late finish was accepted"
  ensure (lateAfterFinishCleanup.outcome == .success)
    s!"finish-then-cleanup: late finish changed outcome to {repr lateAfterFinishCleanup.outcome}"
  ensure (lateAfterFinishCleanup.state == cleanupAfterFinish.state)
    "finish-then-cleanup: late finish changed the state"

  -- Cleanup then finish on an observing attempt.
  let observingCleanFirst : AttemptState := { phase := .observing, cleanedUp := false }
  let cleanedObserving ← cleanupFirst "cleanup-then-finish (observing)" observingCleanFirst
  let firstOutcome : AttemptOutcome := .providerError (some 500) (some "server_error")
  let finishAfterCleanup := cleanedObserving.finish firstOutcome
  ensure finishAfterCleanup.accepted "cleanup-then-finish: finish accepted was false"
  ensure (finishAfterCleanup.outcome == firstOutcome)
    s!"cleanup-then-finish: outcome {repr finishAfterCleanup.outcome} differs"
  ensure (finishAfterCleanup.state.phase == .terminal firstOutcome)
    s!"cleanup-then-finish: phase {repr finishAfterCleanup.state.phase} differs"
  ensure (finishAfterCleanup.state.cleanedUp == true)
    "cleanup-then-finish: finish cleared cleanedUp set by earlier cleanup"
  let lateFinishAfterCleanup := finishAfterCleanup.state.finish .success
  ensure (!lateFinishAfterCleanup.accepted)
    "cleanup-then-finish: second finish was accepted"
  ensure (lateFinishAfterCleanup.outcome == firstOutcome)
    s!"cleanup-then-finish: second finish changed outcome to {repr lateFinishAfterCleanup.outcome}"
  ensure (lateFinishAfterCleanup.state == finishAfterCleanup.state)
    "cleanup-then-finish: second finish changed the state"
  expectCleanedNoOp "cleanup-then-finish after finish" finishAfterCleanup.state

  -- Cleanup on admitted before startObserving and finish.
  let admitted : AttemptState := { phase := .admitted, cleanedUp := false }
  let cleanedAdmitted ← cleanupFirst "cleanup on admitted" admitted
  let observingAfterCleanup := cleanedAdmitted.startObserving
  ensure (observingAfterCleanup.phase == .observing)
    s!"cleanup on admitted: startObserving produced phase {repr observingAfterCleanup.phase}"
  ensure (observingAfterCleanup.cleanedUp == true)
    "cleanup on admitted: startObserving cleared cleanedUp"
  let finishAfterAdmittedCleanup := observingAfterCleanup.finish .deadline
  ensure finishAfterAdmittedCleanup.accepted
    "cleanup on admitted: finish accepted was false"
  ensure (finishAfterAdmittedCleanup.outcome == .deadline)
    s!"cleanup on admitted: outcome {repr finishAfterAdmittedCleanup.outcome} differs"
  ensure (finishAfterAdmittedCleanup.state.phase == .terminal .deadline)
    s!"cleanup on admitted: phase {repr finishAfterAdmittedCleanup.state.phase} differs"
  ensure (finishAfterAdmittedCleanup.state.cleanedUp == true)
    "cleanup on admitted: finish cleared cleanedUp"
  let lateAfterAdmittedCleanup := finishAfterAdmittedCleanup.state.finish .success
  ensure (!lateAfterAdmittedCleanup.accepted)
    "cleanup on admitted: late finish was accepted"
  ensure (lateAfterAdmittedCleanup.outcome == .deadline)
    s!"cleanup on admitted: late finish changed outcome to {repr lateAfterAdmittedCleanup.outcome}"
  ensure (lateAfterAdmittedCleanup.state == finishAfterAdmittedCleanup.state)
    "cleanup on admitted: late finish changed the state"
  expectCleanedNoOp "cleanup on admitted after finish" finishAfterAdmittedCleanup.state

  -- Cleanup without any finish on admitted and on observing attempts.
  let admittedNoFinish : AttemptState := { phase := .admitted, cleanedUp := false }
  let cleanedNoFinish ← cleanupFirst "cleanup without finish (admitted)" admittedNoFinish
  ensure (cleanedNoFinish.phase == .admitted)
    s!"cleanup without finish admitted: phase {repr cleanedNoFinish.phase} differs"
  ensure (cleanedNoFinish.outcome? == none)
    s!"cleanup without finish admitted: outcome? {repr cleanedNoFinish.outcome?} is not none"
  ensure (cleanedNoFinish.cleanedUp == true)
    "cleanup without finish admitted: cleanedUp was not set"
  let observingNoFinish : AttemptState := { phase := .observing, cleanedUp := false }
  let cleanedObservingNoFinish ← cleanupFirst "cleanup without finish (observing)" observingNoFinish
  ensure (cleanedObservingNoFinish.phase == .observing)
    s!"cleanup without finish observing: phase {repr cleanedObservingNoFinish.phase} differs"
  ensure (cleanedObservingNoFinish.outcome? == none)
    s!"cleanup without finish observing: outcome? {repr cleanedObservingNoFinish.outcome?} is not none"
  ensure (cleanedObservingNoFinish.cleanedUp == true)
    "cleanup without finish observing: cleanedUp was not set"

  IO.println "C8c: PASS"
