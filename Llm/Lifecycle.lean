import Llm.Error
import Llm.Limits
import Llm.Usage
import Llm.Pricing
import Llm.Deployment
import Llm.Request
import Llm.DeepSeek.Snapshot

/-!
# `Llm.Lifecycle`

The pure attempt lifecycle: the closed terminal outcome vocabulary, the first-wins attempt state
with idempotent cleanup, and the payload-free terminal observation. One attempt settles exactly
one outcome regardless of how many finish attempts arrive, cleans up at most once regardless of
when cleanup runs relative to finish, and retains only provider-neutral facts with no payload,
header, URL or credential.
-/

namespace Llm.Lifecycle

open Llm.Error
open Llm.Limits
open Llm.Usage
open Llm.Pricing
open Llm.Deployment
open Llm.Request

/-- The closed terminal outcomes of one attempt. Provider failures carry only a bounded status
and code, never a provider message or payload. -/
inductive AttemptOutcome where
  | success
  | providerError (status : Option Nat) (code : Option String)
  | malformedStream
  | truncated
  | limitBreach (breach : LimitBreach)
  | transportFailure
  | deadline
  | cancelled
  | refused (error : Error)
deriving DecidableEq, Repr

/-- The public phase of an attempt: admitted before observation begins, observing while events
are folded, and terminal once the first outcome has been fixed. -/
inductive AttemptPhase where
  | admitted
  | observing
  | terminal (outcome : AttemptOutcome)
deriving DecidableEq, Repr

/-- The public value of one attempt: its phase and whether cleanup has already run. -/
structure AttemptState where
  phase : AttemptPhase
  cleanedUp : Bool
deriving DecidableEq, Repr

/-- The result of a finish attempt: the resulting state, whether this call was the accepted
first finish, and the terminal outcome fixed for the attempt. -/
structure FinishResult where
  state : AttemptState
  accepted : Bool
  outcome : AttemptOutcome
deriving DecidableEq, Repr

/-- The result of a cleanup attempt: the resulting state and whether this call performed the
one cleanup. -/
structure CleanupResult where
  state : AttemptState
  performed : Bool
deriving DecidableEq, Repr

namespace AttemptState

/-- Begin observation: an admitted attempt moves to observing; observing and terminal attempts
are unchanged. -/
def startObserving (state : AttemptState) : AttemptState :=
  match state.phase with
  | .admitted => { state with phase := .observing }
  | .observing => state
  | .terminal _ => state

/-- Settle the attempt with a requested outcome. The first finish on a non-terminal attempt is
accepted and fixes the outcome; any later finish leaves the existing terminal state and outcome
unchanged with `accepted := false`. An admitted attempt may finish directly before observation. -/
def finish (state : AttemptState) (requestedOutcome : AttemptOutcome) : FinishResult :=
  match state.phase with
  | .terminal existing =>
      { state := state, accepted := false, outcome := existing }
  | .admitted =>
      { state := { state with phase := .terminal requestedOutcome },
        accepted := true,
        outcome := requestedOutcome }
  | .observing =>
      { state := { state with phase := .terminal requestedOutcome },
        accepted := true,
        outcome := requestedOutcome }

/-- Perform cleanup at most once, independently of finish ordering. The first call marks the
attempt cleaned up and reports `performed := true`; every later call returns the state unchanged
with `performed := false`. -/
def cleanupOnce (state : AttemptState) : CleanupResult :=
  if state.cleanedUp then
    { state := state, performed := false }
  else
    { state := { state with cleanedUp := true }, performed := true }

/-- The fixed terminal outcome of the attempt, if it has reached a terminal phase. -/
def outcome? (state : AttemptState) : Option AttemptOutcome :=
  match state.phase with
  | .terminal outcome => some outcome
  | .admitted => none
  | .observing => none

/-- Whether the attempt has fixed a terminal outcome. -/
def isTerminal (state : AttemptState) : Bool :=
  match state.phase with
  | .terminal _ => true
  | .admitted => false
  | .observing => false

end AttemptState

/-- A terminal observation of one attempt: provider, operation, models, deployment id, usage
role, outcome, retained usage facts, optional cost estimate, SSE event count, trailing-usage
flag, response byte count and whether optional observation was truncated. Observation truncation
is carried separately from the terminal outcome. It carries no request or response body,
header, URL or credential. -/
structure Observation where
  provider : ProviderId
  operation : Operation
  requestedModel : String
  deploymentId : Option String
  observedModel : Option String
  usageRole : UsageRole
  outcome : AttemptOutcome
  usage : UsageReport
  cost : Option PriceEstimate
  sseEvents : Nat
  trailingUsage : Bool
  responseBytes : Nat
  observationTruncated : Bool
deriving DecidableEq, Repr

namespace Observation

/-- Build a terminal observation from the admitted request summary, optional deployment id and
explicit usage role, the settled attempt outcome, the observed stream snapshot and an optional
price estimate. Only payload-free facts are copied; no body, header, URL or credential enters
the observation. -/
def ofAttempt
    (requestSummary : RequestSummary)
    (deploymentId : Option DeploymentId)
    (usageRole : UsageRole)
    (outcome : AttemptOutcome)
    (snapshot : Llm.DeepSeek.ObserveSnapshot)
    (cost : Option PriceEstimate) : Observation :=
  {
    provider := requestSummary.provider
    operation := requestSummary.operation
    requestedModel := requestSummary.requestedModel
    deploymentId := deploymentId.map DeploymentId.value
    observedModel := snapshot.observedModel
    usageRole := usageRole
    outcome := outcome
    usage := snapshot.usage
    cost := cost
    sseEvents := snapshot.eventCount
    trailingUsage := snapshot.trailingUsage
    responseBytes := snapshot.observedBytes
    observationTruncated := snapshot.observationTruncated
  }

end Observation

end Llm.Lifecycle
