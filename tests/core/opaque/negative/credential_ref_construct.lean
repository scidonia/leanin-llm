-- expect: structure
import Llm

def probe : Llm.Deployment.CredentialRef :=
  { labelValue := "x" }
