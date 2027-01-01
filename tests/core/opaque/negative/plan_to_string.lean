-- expect: ToString
import Llm

def probe (p : Llm.DeepSeek.ExchangePlan) : String :=
  toString p
