/-!
# `Llm.Limits`

Request admission bounds and stream observation bounds. Every bound is enforced with a strict
`>` comparison: the limit itself is admitted and `limit + 1` breaches. Adapted from `sc-omp-proxy`
(`ScOmpProxy.Limits`) at commit `773b3b1e43286821c738c3d7aa39d7a8e8ea8ec5`, keeping only the core
request and stream bounds (HTTP, queue and OTLP limits removed).
-/

namespace Llm.Limits

/-- Bounds applied before admitting a native request body. A DeepSeek request allows no caller
native headers (`maxNativeHeaders := 0`). -/
structure RequestLimits where
  maxBodyBytes : Nat := 1048576
  maxJsonDepth : Nat := 32
  maxNativeHeaders : Nat := 0
deriving DecidableEq, Repr

/-- The request defaults. -/
def RequestLimits.default : RequestLimits := {}

/-- Whether a body byte count exceeds the body bound. -/
def RequestLimits.exceedsBodyBytes (limits : RequestLimits) (byteCount : Nat) : Bool :=
  byteCount > limits.maxBodyBytes

/-- Whether a JSON nesting depth exceeds the depth bound. -/
def RequestLimits.exceedsJsonDepth (limits : RequestLimits) (depth : Nat) : Bool :=
  depth > limits.maxJsonDepth

/-- Response and SSE stream bounds. `maxResponseBytes` is unbounded by default; native response
bytes are preserved and counted. Pending-event and response bounds are checked before buffering,
and stream limit breaches are model states, not admission errors. -/
structure StreamLimits where
  maxResponseBytes : Option Nat := none
  maxPendingEventBytes : Nat := 1048576
deriving DecidableEq, Repr

/-- The stream defaults. -/
def StreamLimits.default : StreamLimits := {}

/-- Whether observed response bytes exceed the configured response bound. -/
def StreamLimits.exceedsResponseBytes (limits : StreamLimits) (observedBytes : Nat) : Bool :=
  match limits.maxResponseBytes with
  | some limit => observedBytes > limit
  | none => false

/-- Whether observed pending-event bytes exceed the pending-event bound. -/
def StreamLimits.exceedsPendingEventBytes (limits : StreamLimits) (observedBytes : Nat) : Bool :=
  observedBytes > limits.maxPendingEventBytes

/-- A response or stream boundary breach observed while forwarding. At a breach the recorded
observed byte count is `limit + 1`, the first byte that would exceed the bound. -/
inductive LimitBreach where
  | responseBytes (observedBytes limitBytes : Nat)
  | pendingEventBytes (observedBytes limitBytes : Nat)
deriving DecidableEq, Repr

/-- The breach recorded when response byte `limit + 1` would exceed a response limit. -/
def LimitBreach.responseBytesAt (limitBytes : Nat) : LimitBreach :=
  .responseBytes (limitBytes + 1) limitBytes

/-- The breach recorded when pending-event byte `limit + 1` would exceed a pending-event limit. -/
def LimitBreach.pendingEventBytesAt (limitBytes : Nat) : LimitBreach :=
  .pendingEventBytes (limitBytes + 1) limitBytes

end Llm.Limits
