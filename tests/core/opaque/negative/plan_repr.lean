-- expect: Repr
import Llm

def probe (p : Llm.DeepSeek.ExchangePlan) : String :=
  repr p
