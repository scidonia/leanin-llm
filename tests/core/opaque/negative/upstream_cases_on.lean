-- expect: not an inductive type
import Llm

def probe (u : Llm.Request.UpstreamRequest) : Bool :=
  let ⟨_, _, _, _, _, _⟩ := u
  true
