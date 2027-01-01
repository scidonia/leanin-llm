import Llm.Request
import Llm.OpenAI.Inspect
import Llm.OpenAI.Plan
import Llm.OpenAI.Finite

/-!
# `Llm.OpenAI`

Provider facade for OpenAI: request admission through the provider-dispatched
`Llm.Request.admit`, planning and prepared upstream requests through `Llm.OpenAI.Plan`, and
finite-response classification through `Llm.OpenAI.Finite`.
-/

namespace Llm.OpenAI

/-- Admit an OpenAI native request under the request limits. -/
def admit (limits : Llm.Limits.RequestLimits) (input : Llm.Request.RequestInput) :
    Except Llm.Error.Error Llm.Request.ValidatedRequest :=
  Llm.Request.admit limits input

end Llm.OpenAI
