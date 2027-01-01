import Llm.Limits
import Llm.Usage

/-!
# `Llm.Snapshot`

The provider-neutral payload-free facts observed from one provider response stream, exposed as
`Llm.Snapshot.ObserveSnapshot`.
-/

namespace Llm.Snapshot

open Llm.Limits
open Llm.Usage

/-- Read-only facts of an observed response stream, with no payload, message or raw bytes. -/
structure ObserveSnapshot where
  usage : UsageReport
  finishReason : Option String
  observedModel : Option String
  done : Bool
  trailingUsage : Bool
  eventCount : Nat
  jsonEventCount : Nat
  invalidEventCount : Nat
  usageEventCount : Nat
  observedBytes : Nat
  breach : Option LimitBreach
  sawErrorEvent : Bool
  errorEventType : Option String
  errorEventCode : Option String
  pendingEventAtEnd : Bool
  observationTruncated : Bool
deriving DecidableEq, Repr

end Llm.Snapshot
