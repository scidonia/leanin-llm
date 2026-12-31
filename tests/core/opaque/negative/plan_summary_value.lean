-- expect: summaryValue
import Llm

def probe (p : Llm.DeepSeek.ExchangePlan) : Bool :=
  p.summaryValue.provider == Llm.Deployment.ProviderId.deepSeek
