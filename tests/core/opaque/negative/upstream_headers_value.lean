-- expect: headersValue
import Llm

def probe (u : Llm.Request.UpstreamRequest) : Bool :=
  u.headersValue.isEmpty
