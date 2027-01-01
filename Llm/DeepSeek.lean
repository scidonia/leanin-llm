import Llm.DeepSeek.Inspect
import Llm.DeepSeek.Plan
import Llm.DeepSeek.Sse
import Llm.DeepSeek.Observe
import Llm.DeepSeek.Finite
import Llm.Request

/-!
# `Llm.DeepSeek`

The DeepSeek provider entry point: request inspection and admission, with the provider's planning,
SSE observation and upstream request builders added alongside.
-/

namespace Llm.DeepSeek

/-- Admit a DeepSeek request under the request limits. -/
def admit (limits : Llm.Limits.RequestLimits) (input : Llm.Request.RequestInput) :
    Except Llm.Error.Error Llm.Request.ValidatedRequest :=
  Llm.Request.admit limits input

end Llm.DeepSeek
