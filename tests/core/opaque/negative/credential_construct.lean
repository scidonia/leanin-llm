-- expect: structure
import Llm

def probe : Llm.DeepSeek.Credential :=
  { secretValue := "x" }
