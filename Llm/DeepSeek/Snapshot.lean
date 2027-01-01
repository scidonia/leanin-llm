import Llm.Limits
import Llm.Usage

/-!
# `Llm.DeepSeek.Snapshot`

The payload-free facts observed from one DeepSeek response stream. Kept in its own module so the
observer and the attempt lifecycle can both refer to the snapshot without an import cycle.
-/

namespace Llm.DeepSeek

open Llm.Limits
open Llm.Usage

/-- Read-only facts of an observed DeepSeek stream, with no payload, message or raw bytes. -/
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

end Llm.DeepSeek
