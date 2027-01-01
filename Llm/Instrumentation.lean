import Llm.Lifecycle
import Llm.Deployment

/-!
# `Llm.Instrumentation`

The OpenTelemetry-independent lifecycle hook surface: ingress start/end and attempt start/end
boundaries, the closed payload-free facts carried to each callback, opaque caller-token handles
returned at start and passed to the matching end, a no-op default, and exception-contained
invocation helpers. Hook facts carry only validated enum values, a configured deployment id, a
parent ingress handle and the payload-free terminal observation; no request or response content,
URL, header, credential or exception text enters a hook. The core holds no handle table or shared
mutable state: a handle carries only a caller-owned token and is threaded by the caller from
start to the matching end.
-/

namespace Llm.Instrumentation

open Llm.Deployment
open Llm.Lifecycle

/-- Which boundary observed an exchange: the direct client or the gateway. -/
inductive Surface where
  | client
  | gateway
deriving DecidableEq, Repr

/-- The closed terminal outcomes of one ingress boundary. It names the outcome category only and
never carries an error value, message or payload. -/
inductive IngressOutcome where
  | completed
  | refused
  | cancelled
  | deadline
  | limitBreach
  | closedEarly
  | failed
deriving DecidableEq, Repr

/-- Facts known when an ingress boundary starts: only the observing surface. -/
structure IngressFacts where
  surface : Surface
deriving DecidableEq, Repr

/-- Facts known when an ingress boundary ends: the closed outcome and, once an exchange was
dispatched, its response delivery mode. -/
structure IngressEndFacts where
  outcome : IngressOutcome
  mode : Option Mode := Option.none
deriving DecidableEq, Repr

private structure IngressHandleImpl where
  tokenValue : Option USize
deriving DecidableEq, Repr

/-- An opaque ingress handle returned by an ingress-start callback and passed unchanged to the
matching ingress-end callback. It carries only a caller-owned token built by `ofToken` or the
default `none`; no constructor accepts request or response content, URLs, headers, credentials or
exception values. -/
@[irreducible] def IngressHandle : Type := IngressHandleImpl

private def mkIngressHandle (token : Option USize) : IngressHandle := by
  unfold IngressHandle
  exact { tokenValue := token }

namespace IngressHandle

instance : DecidableEq IngressHandle := by
  unfold IngressHandle
  exact inferInstance

instance : Repr IngressHandle := by
  unfold IngressHandle
  exact inferInstance

/-- The default no-op ingress handle, carrying no caller token. -/
def none : IngressHandle := mkIngressHandle Option.none

/-- Build an ingress handle carrying a caller-owned token, used by a hook implementation to
associate its live context with the boundary. -/
def ofToken (token : USize) : IngressHandle := mkIngressHandle (Option.some token)

/-- The caller-owned token of an ingress handle, absent for the default no-op handle. -/
def token? (handle : IngressHandle) : Option USize := by
  unfold IngressHandle at handle
  have impl : IngressHandleImpl := handle
  exact impl.tokenValue

end IngressHandle

private structure AttemptHandleImpl where
  tokenValue : Option USize
deriving DecidableEq, Repr

/-- An opaque attempt handle returned by an attempt-start callback and passed unchanged to the
matching attempt-end callback. It carries only a caller-owned token built by `ofToken` or the
default `none`; no constructor accepts request or response content, URLs, headers, credentials or
exception values. It is a distinct type from `IngressHandle`, so a handle from one boundary cannot
be passed to the other boundary's end callback. -/
@[irreducible] def AttemptHandle : Type := AttemptHandleImpl

private def mkAttemptHandle (token : Option USize) : AttemptHandle := by
  unfold AttemptHandle
  exact { tokenValue := token }

namespace AttemptHandle

instance : DecidableEq AttemptHandle := by
  unfold AttemptHandle
  exact inferInstance

instance : Repr AttemptHandle := by
  unfold AttemptHandle
  exact inferInstance

/-- The default no-op attempt handle, carrying no caller token. -/
def none : AttemptHandle := mkAttemptHandle Option.none

/-- Build an attempt handle carrying a caller-owned token, used by a hook implementation to
associate its live context with the boundary. -/
def ofToken (token : USize) : AttemptHandle := mkAttemptHandle (Option.some token)

/-- The caller-owned token of an attempt handle, absent for the default no-op handle. -/
def token? (handle : AttemptHandle) : Option USize := by
  unfold AttemptHandle at handle
  have impl : AttemptHandleImpl := handle
  exact impl.tokenValue

end AttemptHandle

/-- Facts known when an attempt boundary starts. Every field is a validated enum value, a
configured deployment id, or a parent ingress handle; there is no raw caller model string, URL,
header, credential or payload. -/
structure AttemptFacts where
  provider : ProviderId
  operation : Operation
  mode : Mode
  usageRole : UsageRole
  deploymentId : Option String
  parent : Option IngressHandle := Option.none
deriving DecidableEq, Repr

/-- The lifecycle hook surface. Every callback defaults to a no-op, so `Hooks.noop` leaves
inference behavior unchanged. A start callback returns an opaque handle that the matching end
callback receives unchanged, and an end callback receives only payload-free facts or the
payload-free terminal observation. -/
structure Hooks where
  ingressStart : IngressFacts → IO IngressHandle := fun _ => pure IngressHandle.none
  ingressEnd : IngressHandle → IngressEndFacts → IO Unit := fun _ _ => pure ()
  attemptStart : AttemptFacts → IO AttemptHandle := fun _ => pure AttemptHandle.none
  attemptEnd : AttemptHandle → Observation → IO Unit := fun _ _ => pure ()

namespace Hooks

/-- The default no-op hooks: every start returns the default handle and every end does nothing. -/
def noop : Hooks := {}

/-- Invoke the ingress-start callback, containing any exception it throws and substituting the
default no-op handle, so a failing hook never fails an inference exchange. -/
def runIngressStart (hooks : Hooks) (facts : IngressFacts) : IO IngressHandle := do
  try
    hooks.ingressStart facts
  catch _ =>
    pure IngressHandle.none

/-- Invoke the ingress-end callback, containing and ignoring any exception it throws. -/
def runIngressEnd (hooks : Hooks) (handle : IngressHandle) (facts : IngressEndFacts) :
    IO Unit := do
  try
    hooks.ingressEnd handle facts
  catch _ =>
    pure ()

/-- Invoke the attempt-start callback, containing any exception it throws and substituting the
default no-op handle, so a failing hook never fails an inference exchange. -/
def runAttemptStart (hooks : Hooks) (facts : AttemptFacts) : IO AttemptHandle := do
  try
    hooks.attemptStart facts
  catch _ =>
    pure AttemptHandle.none

/-- Invoke the attempt-end callback, containing and ignoring any exception it throws. -/
def runAttemptEnd (hooks : Hooks) (handle : AttemptHandle) (observation : Observation) :
    IO Unit := do
  try
    hooks.attemptEnd handle observation
  catch _ =>
    pure ()

end Hooks

end Llm.Instrumentation
