-- expect: not an inductive type
import Llm

def probe (r : Llm.Request.ValidatedRequest) : Bool :=
  let ⟨_, _⟩ := r
  true
