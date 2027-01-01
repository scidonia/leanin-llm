-- expect: tokenValue
import Llm

def probe (h : Llm.Instrumentation.IngressHandle) : Option USize :=
  h.tokenValue
