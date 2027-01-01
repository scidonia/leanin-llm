-- expect: IngressHandle
import Llm

def probe (h : Llm.Instrumentation.AttemptHandle)
    (f : Llm.Instrumentation.IngressHandle → IO Unit) : IO Unit :=
  f h
