-- expect: structure
import Llm

def probe (r : Llm.Request.ValidatedRequest) (d : Llm.Deployment.Deployment) :
    Llm.DeepSeek.ExchangePlan :=
  { requestValue := r, deploymentValue := d, upstreamModelValue := "deepseek-chat" }
