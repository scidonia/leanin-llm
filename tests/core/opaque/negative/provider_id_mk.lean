-- expect: ProviderId.mk
import Llm

def probe : Bool :=
  Llm.Deployment.ProviderId.mk "" == Llm.Deployment.ProviderId.deepSeek
