-- expect: UpstreamRequest
import Llm

def probe (p : Llm.DeepSeek.ExchangePlan) : ByteArray :=
  Llm.Request.bodyBytes p
