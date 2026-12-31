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

def firstOutcomes : List AttemptOutcome := [
  .success,
  .providerError (some 429) (some "rate_limit"),
  .limitBreach (.responseBytes 4 3),
  .refused { code := .deploymentNotFound, param := some "deployment" },
  .cancelled
]

def expectFirstWins (first : AttemptOutcome) : IO Unit := do
  let start : AttemptState := { phase := .observing, cleanedUp := false }
  let firstResult := start.finish first
  ensure firstResult.accepted
    s!"first finish {repr first}: expected accepted == true"
  ensure (firstResult.outcome == first)
    s!"first finish {repr first}: outcome {repr firstResult.outcome} differs"
  ensure (firstResult.state.phase == .terminal first)
    s!"first finish {repr first}: phase {repr firstResult.state.phase} differs"
  let laterOutcomes := allOutcomes.filter (fun outcome => !(outcome == first))
  for other in laterOutcomes do
    let late := firstResult.state.finish other
    ensure (!late.accepted)
      s!"late finish {repr other} after {repr first}: expected accepted == false"
    ensure (late.outcome == first)
      s!"late finish {repr other} after {repr first}: outcome {repr late.outcome} differs"
    ensure (late.state == firstResult.state)
      s!"late finish {repr other} after {repr first}: state changed"
    ensure (late.state.phase == .terminal first)
      s!"late finish {repr other} after {repr first}: phase {repr late.state.phase} differs"

def main : IO Unit := do
  for first in firstOutcomes do
    expectFirstWins first
  let admitted : AttemptState := { phase := .admitted, cleanedUp := false }
  let direct := admitted.finish .cancelled
  ensure direct.accepted "admitted direct finish .cancelled: expected accepted == true"
  ensure (direct.outcome == .cancelled)
    s!"admitted direct finish: outcome {repr direct.outcome} differs"
  ensure (direct.state.phase == .terminal .cancelled)
    s!"admitted direct finish: phase {repr direct.state.phase} differs"
  let late := direct.state.finish .success
  ensure (!late.accepted) "admitted direct finish: late success was accepted"
  ensure (late.outcome == .cancelled)
    s!"admitted direct finish: late success changed outcome to {repr late.outcome}"
  ensure (late.state == direct.state)
    "admitted direct finish: late success changed state"
  ensure (late.state.phase == .terminal .cancelled)
    s!"admitted direct finish: late success changed phase to {repr late.state.phase}"
  IO.println "C8a: PASS"
