-- expect: deploymentValue
import Llm

def probe (p : Llm.DeepSeek.ExchangePlan) : Bool :=
  p.deploymentValue.requestedModel == "deepseek-chat"
