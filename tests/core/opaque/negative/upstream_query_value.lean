-- expect: queryValue
import Llm

def probe (u : Llm.Request.UpstreamRequest) : Bool :=
  u.queryValue == none
