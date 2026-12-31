-- expect: originValue
import Llm

def probe (u : Llm.Request.UpstreamRequest) : String :=
  u.originValue
