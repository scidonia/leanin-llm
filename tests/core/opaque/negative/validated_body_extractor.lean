-- expect: UpstreamRequest
import Llm

def probe (r : Llm.Request.ValidatedRequest) : ByteArray :=
  Llm.Request.bodyBytes r
