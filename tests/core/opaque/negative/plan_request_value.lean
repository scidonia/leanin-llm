-- expect: requestValue
import Llm

def probe (p : Llm.DeepSeek.ExchangePlan) : Bool :=
  p.requestValue == p.requestValue
