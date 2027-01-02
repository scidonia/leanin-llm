import Llm.Anthropic.Inspect
import Llm.Anthropic.Plan
import Llm.Anthropic.Finite
import Llm.Request

/-!
# `Llm.Anthropic`

The Anthropic provider entry point: request inspection, admission and exchange planning. Provider
finite classification and observation are added alongside as their modules land.
-/

namespace Llm.Anthropic

/-- Admit an Anthropic request under the request limits. -/
def admit (limits : Llm.Limits.RequestLimits) (input : Llm.Request.RequestInput) :
    Except Llm.Error.Error Llm.Request.ValidatedRequest :=
  Llm.Request.admit limits input

end Llm.Anthropic
