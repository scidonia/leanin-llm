-- expect: GenericUpstreamRequest
import Llm

def probe (p : Llm.DeepSeek.ExchangePlan) :
    Except Llm.Error.Error Llm.DeepSeek.UpstreamRequest :=
  Llm.Request.assembleUpstream p "/chat/completions" none [("X-Evil", "1")]
