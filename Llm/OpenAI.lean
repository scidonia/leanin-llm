import Llm.Request
import Llm.OpenAI.Inspect
import Llm.OpenAI.Responses.Inspect
import Llm.OpenAI.Plan
import Llm.OpenAI.Finite
import Llm.OpenAI.Responses.Finite
import Llm.OpenAI.Responses.Observe
import Llm.OpenAI.Observe

/-!
# `Llm.OpenAI`

Provider facade for OpenAI: request admission through the provider-dispatched
`Llm.Request.admit` for Chat Completions and Responses (with the Responses inspector in
`Llm.OpenAI.Responses.Inspect`), planning and prepared upstream requests for Chat Completions
and Responses through `Llm.OpenAI.Plan`, Chat Completions finite-response classification
through `Llm.OpenAI.Finite` and Responses finite-response classification through
`Llm.OpenAI.Responses.Finite`, Chat Completions streaming observation through
`Llm.OpenAI.Observe`, and Responses streaming observation through
`Llm.OpenAI.Responses.Observe`.
-/

namespace Llm.OpenAI

/-- Admit an OpenAI native request under the request limits. -/
def admit (limits : Llm.Limits.RequestLimits) (input : Llm.Request.RequestInput) :
    Except Llm.Error.Error Llm.Request.ValidatedRequest :=
  Llm.Request.admit limits input

end Llm.OpenAI
