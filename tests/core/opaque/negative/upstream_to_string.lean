-- expect: ToString
import Llm

def probe (u : Llm.Request.UpstreamRequest) : String :=
  toString u
