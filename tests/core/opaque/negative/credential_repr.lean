-- expect: Repr
import Llm

def probe (c : Llm.DeepSeek.Credential) : String :=
  repr c
