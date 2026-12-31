-- expect: bodyValue
import Llm

def probe (r : Llm.Request.ValidatedRequest) : Bool :=
  r.bodyValue.isEmpty
