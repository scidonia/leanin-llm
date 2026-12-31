-- expect: structure
import Llm

def probe (r : Llm.Request.ValidatedRequest) : Llm.Request.ValidatedRequest :=
  { summaryValue := Llm.Request.summary r, bodyValue := ByteArray.empty }
