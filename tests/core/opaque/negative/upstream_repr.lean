-- expect: Repr
import Llm

def probe (u : Llm.Request.UpstreamRequest) : String :=
  repr u
