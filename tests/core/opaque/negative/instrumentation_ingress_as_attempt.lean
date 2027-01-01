-- expect: AttemptHandle
import Llm

def probe (h : Llm.Instrumentation.IngressHandle)
    (f : Llm.Instrumentation.AttemptHandle → IO Unit) : IO Unit :=
  f h
