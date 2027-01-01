-- expect: structure
import Llm

def probe : Llm.Deployment.ProviderId :=
  { impl := "x" }
