-- expect: not an inductive type
import Llm

def probe (c : Llm.DeepSeek.Credential) : Bool :=
  let ⟨_⟩ := c
  true
