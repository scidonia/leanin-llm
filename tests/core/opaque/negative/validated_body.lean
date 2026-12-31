-- expect: body
import Llm

def probe (r : Llm.Request.ValidatedRequest) : Bool :=
  r.body.isEmpty
