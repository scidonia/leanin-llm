-- expect: ToString
import Llm

def probe (ref : Llm.Deployment.CredentialRef) : String :=
  toString ref
