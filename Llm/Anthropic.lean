import Llm.Anthropic.Inspect
import Llm.Anthropic.Plan
import Llm.Anthropic.Finite
import Llm.Request

/-!
# `Llm.Anthropic`

The Anthropic Messages provider entry point: request inspection and admission, deployment
planning, prepared upstream requests and finite response classification.
-/

namespace Llm.Anthropic

/-- Admit an Anthropic request under the request limits. -/
def admit (limits : Llm.Limits.RequestLimits) (input : Llm.Request.RequestInput) :
    Except Llm.Error.Error Llm.Request.ValidatedRequest :=
  Llm.Request.admit limits input

end Llm.Anthropic
