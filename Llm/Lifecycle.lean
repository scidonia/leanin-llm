import Llm.Error
import Llm.Limits

/-!
# `Llm.Lifecycle`

The pure attempt lifecycle: the closed terminal outcome vocabulary and, alongside it, the
first-wins attempt state, cleanup and terminal observation. This module currently defines the
outcome vocabulary used by stream observation classification.
-/

namespace Llm.Lifecycle

open Llm.Error
open Llm.Limits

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

end Llm.Lifecycle
