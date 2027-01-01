-- expect: summaryValue
import Llm

def probe (r : Llm.Request.ValidatedRequest) : String :=
  r.summaryValue.requestedModel
