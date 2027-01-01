-- expect: not an inductive type
import Llm

def probe (ref : Llm.Deployment.CredentialRef) : Bool :=
  let ⟨_⟩ := ref
  true
