-- expect: secretValue
import Llm

def probe (c : Llm.DeepSeek.Credential) : Bool :=
  c.secretValue == "x"
