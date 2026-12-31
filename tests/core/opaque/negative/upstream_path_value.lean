-- expect: pathValue
import Llm

def probe (u : Llm.Request.UpstreamRequest) : String :=
  u.pathValue
