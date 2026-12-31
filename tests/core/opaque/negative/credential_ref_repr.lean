-- expect: Repr
import Llm

def probe (ref : Llm.Deployment.CredentialRef) : String :=
  repr ref
