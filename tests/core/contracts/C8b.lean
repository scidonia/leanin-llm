import Llm

open Llm.Error
open Llm.Limits
open Llm.Lifecycle

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def allOutcomes : List AttemptOutcome := [
  .success,
  .providerError (some 500) (some "server_error"),
  .malformedStream,
  .truncated,
  .limitBreach (.responseBytes 4 3),
  .limitBreach (.pendingEventBytes 11 10),
  .transportFailure,
  .deadline,
  .cancelled,
  .refused { code := .deploymentNotFound, param := some "deployment" }
]

def expectAccessors (label : String) (state : AttemptState) : IO Unit := do
  match state.phase with
  | .terminal outcome =>
      ensure (state.outcome? == some outcome)
        s!"{label}: outcome? {repr state.outcome?} is not some terminal outcome"
      ensure (state.isTerminal == true)
        s!"{label}: isTerminal {repr state.isTerminal} is not true"
  | .admitted =>
      ensure (state.outcome? == none)
        s!"{label}: admitted outcome? {repr state.outcome?} is not none"
      ensure (state.isTerminal == false)
        s!"{label}: admitted isTerminal {repr state.isTerminal} is not false"
  | .observing =>
      ensure (state.outcome? == none)
        s!"{label}: observing outcome? {repr state.outcome?} is not none"
      ensure (state.isTerminal == false)
        s!"{label}: observing isTerminal {repr state.isTerminal} is not false"

def main : IO Unit := do
  let admitted : AttemptState := { phase := .admitted, cleanedUp := false }
  expectAccessors "admitted" admitted
  let observing := admitted.startObserving
  ensure (observing.phase == .observing)
    s!"admitted startObserving: phase {repr observing.phase} is not observing"
  ensure (observing.cleanedUp == admitted.cleanedUp)
    "admitted startObserving changed cleanedUp"
  expectAccessors "observing" observing
  ensure (observing.startObserving == observing)
    "observing startObserving changed the state"

  let terminalAdmittedResult := admitted.finish .deadline
  ensure terminalAdmittedResult.accepted "admitted finish: accepted was false"
  ensure (terminalAdmittedResult.outcome == .deadline)
    s!"admitted finish: outcome {repr terminalAdmittedResult.outcome} differs"
  ensure (terminalAdmittedResult.state.phase == .terminal .deadline)
    s!"admitted finish: phase {repr terminalAdmittedResult.state.phase} differs"
  ensure (terminalAdmittedResult.state.cleanedUp == admitted.cleanedUp)
    "admitted finish: cleanedUp differs from the value before finish"
  ensure (terminalAdmittedResult.state.cleanedUp == false)
    "admitted finish: cleanedUp was set when previously false"
  expectAccessors "terminal from admitted" terminalAdmittedResult.state
  ensure (terminalAdmittedResult.state.startObserving == terminalAdmittedResult.state)
    "terminal from admitted: startObserving changed the state"

  let terminalObservingResult := observing.finish .success
  ensure terminalObservingResult.accepted "observing finish: accepted was false"
  ensure (terminalObservingResult.outcome == .success)
    s!"observing finish: outcome {repr terminalObservingResult.outcome} differs"
  ensure (terminalObservingResult.state.phase == .terminal .success)
    s!"observing finish: phase {repr terminalObservingResult.state.phase} differs"
  ensure (terminalObservingResult.state.cleanedUp == observing.cleanedUp)
    "observing finish: cleanedUp differs from the value before finish"
  ensure (terminalObservingResult.state.cleanedUp == false)
    "observing finish: cleanedUp was set when previously false"
  expectAccessors "terminal from observing" terminalObservingResult.state
  ensure (terminalObservingResult.state.startObserving == terminalObservingResult.state)
    "terminal from observing: startObserving changed the state"

  let admittedCleaned : AttemptState := { phase := .admitted, cleanedUp := true }
  let observingCleaned : AttemptState := { phase := .observing, cleanedUp := true }
  let terminalFromAdmittedCleaned := admittedCleaned.finish .cancelled
  ensure terminalFromAdmittedCleaned.accepted
    "cleaned admitted finish: accepted was false"
  ensure (terminalFromAdmittedCleaned.outcome == .cancelled)
    s!"cleaned admitted finish: outcome {repr terminalFromAdmittedCleaned.outcome} differs"
  ensure (terminalFromAdmittedCleaned.state.phase == .terminal .cancelled)
    s!"cleaned admitted finish: phase {repr terminalFromAdmittedCleaned.state.phase} differs"
  ensure (terminalFromAdmittedCleaned.state.cleanedUp == admittedCleaned.cleanedUp)
    "cleaned admitted finish: cleanedUp differs from the value before finish"
  ensure (terminalFromAdmittedCleaned.state.cleanedUp == true)
    "cleaned admitted finish: cleanedUp was cleared when previously true"
  expectAccessors "terminal from cleaned admitted" terminalFromAdmittedCleaned.state

  let terminalFromObservingCleaned := observingCleaned.finish .truncated
  ensure terminalFromObservingCleaned.accepted
    "cleaned observing finish: accepted was false"
  ensure (terminalFromObservingCleaned.outcome == .truncated)
    s!"cleaned observing finish: outcome {repr terminalFromObservingCleaned.outcome} differs"
  ensure (terminalFromObservingCleaned.state.phase == .terminal .truncated)
    s!"cleaned observing finish: phase {repr terminalFromObservingCleaned.state.phase} differs"
  ensure (terminalFromObservingCleaned.state.cleanedUp == observingCleaned.cleanedUp)
    "cleaned observing finish: cleanedUp differs from the value before finish"
  ensure (terminalFromObservingCleaned.state.cleanedUp == true)
    "cleaned observing finish: cleanedUp was cleared when previously true"
  expectAccessors "terminal from cleaned observing" terminalFromObservingCleaned.state

  for outcome in allOutcomes do
    for cleaned in ([false, true] : List Bool) do
      let terminal : AttemptState := { phase := .terminal outcome, cleanedUp := cleaned }
      let label := s!"terminal {repr outcome} cleanedUp={cleaned}"
      expectAccessors label terminal
      let observed := terminal.startObserving
      ensure (observed == terminal) s!"{label}: startObserving changed the state"
      ensure (observed.cleanedUp == cleaned)
        s!"{label}: startObserving changed cleanedUp"
      let cleanedResult := terminal.cleanupOnce
      ensure (cleanedResult.state.phase == terminal.phase)
        s!"{label}: cleanupOnce changed the terminal phase to {repr cleanedResult.state.phase}"
      ensure (cleanedResult.state.outcome? == terminal.outcome?)
        s!"{label}: cleanupOnce changed outcome? to {repr cleanedResult.state.outcome?}"

  IO.println "C8b: PASS"
