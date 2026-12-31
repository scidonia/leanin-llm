-- expect: labelValue
import Llm

def probe (ref : Llm.Deployment.CredentialRef) : Bool :=
  ref.labelValue == "x"
