-- expect: Repr
import Llm

def probe (r : Llm.Request.ValidatedRequest) : String :=
  repr r
