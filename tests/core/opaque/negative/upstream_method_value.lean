-- expect: methodValue
import Llm

def probe (u : Llm.Request.UpstreamRequest) : String :=
  u.methodValue
