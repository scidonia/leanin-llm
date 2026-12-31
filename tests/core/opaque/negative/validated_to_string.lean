-- expect: ToString
import Llm

def probe (r : Llm.Request.ValidatedRequest) : String :=
  toString r
