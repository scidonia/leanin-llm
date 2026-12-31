-- expect: bodyValue
import Llm

def probe (p : Llm.DeepSeek.ExchangePlan) : Bool :=
  p.bodyValue.isEmpty
