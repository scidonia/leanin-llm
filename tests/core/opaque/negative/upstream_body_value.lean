-- expect: bodyValue
import Llm

def probe (u : Llm.Request.UpstreamRequest) : Bool :=
  u.bodyValue.isEmpty
