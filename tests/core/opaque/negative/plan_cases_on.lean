-- expect: not an inductive type
import Llm

def probe (p : Llm.DeepSeek.ExchangePlan) : Bool :=
  let ⟨_, _, _⟩ := p
  true
