-- expect: USize
import Llm

def probe : Llm.Instrumentation.IngressHandle :=
  Llm.Instrumentation.IngressHandle.ofToken "Bearer SECRET_CREDENTIAL_MARKER"
