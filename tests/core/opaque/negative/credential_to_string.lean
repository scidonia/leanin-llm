-- expect: ToString
import Llm

def probe (c : Llm.DeepSeek.Credential) : String :=
  toString c
