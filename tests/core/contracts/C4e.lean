import Llm

open Llm
open Llm.Error
open Llm.Limits
open Llm.Deployment

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def requireDeploymentId (name : String) : IO DeploymentId := do
  match DeploymentId.ofString name with
  | .ok id => pure id
  | .error e =>
      throw <| IO.userError
        s!"deployment id {repr name}: rejected as {e.code.wireName} param {repr e.param}"

def requireOrigin (text : String) : IO Origin := do
  match Origin.ofString text with
  | .ok origin => pure origin
  | .error e =>
      throw <| IO.userError
        s!"origin {repr text}: rejected as {e.code.wireName} param {repr e.param}"

def requireCredentialRef (label : String) : IO CredentialRef := do
  match CredentialRef.ofString label with
  | .ok ref => pure ref
  | .error e =>
      throw <| IO.userError
        s!"credential reference {repr label}: rejected as {e.code.wireName} param {repr e.param}"

def makeDeployment (idText : String) (requestedModel : String) (originText : String)
    (apiVersion : Option String) (refLabel : String) (role : UsageRole) : IO Deployment := do
  let id ← requireDeploymentId idText
  let origin ← requireOrigin originText
  let credentialRef ← requireCredentialRef refLabel
  pure {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := requestedModel
    upstreamModel := none
    origin := origin
    apiVersion := apiVersion
    credentialRef := credentialRef
    usageRole := role
  }

def admitBody (body : String) : IO Llm.Request.ValidatedRequest := do
  let input : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := body.toUTF8
    nativeHeaders := []
  }
  match Llm.Request.admit RequestLimits.default input with
  | .ok request => pure request
  | .error e =>
      throw <| IO.userError
        s!"admission of {repr body}: expected ok, got {e.code.wireName} param {repr e.param}"

def expectPlan (name : String) (res : Except Error Llm.DeepSeek.ExchangePlan) :
    IO Llm.DeepSeek.ExchangePlan := do
  match res with
  | .ok plan => pure plan
  | .error e =>
      throw <| IO.userError
        s!"{name}: expected plan, got {e.code.wireName} param {repr e.param}"

def main : IO Unit := do
  let one ← makeDeployment "one" "deepseek-chat" "https://api.deepseek.com"
    (some "2024-01-01") "env:DEEPSEEK_PROD_KEY" .owner
  let relay ← makeDeployment "relay" "deepseek-reasoner" "https://api.deepseek.com:8443"
    none "ref-relay" .relay
  let registry ←
    match DeploymentRegistry.ofList [one, relay] with
    | .ok registry => pure registry
    | .error e =>
        throw <| IO.userError
          s!"registry: expected ok, got {e.code.wireName} param {repr e.param}"

  let finiteBody := "{\"model\":\"deepseek-chat\",\"stream\":false,\"messages\":[{}]} \n"
  let finiteRequest ← admitBody finiteBody
  let finitePlan ← expectPlan "finite plan"
    (Llm.DeepSeek.plan registry finiteRequest)
  ensure (Llm.DeepSeek.summary finitePlan == Llm.Request.summary finiteRequest)
    "finite plan summary does not equal Request.summary request"
  ensure (DeploymentId.value (Llm.DeepSeek.deploymentId finitePlan) == "one")
    s!"finite plan deployment id: got {repr (DeploymentId.value (Llm.DeepSeek.deploymentId finitePlan))}"
  ensure (Llm.DeepSeek.requestedModel finitePlan == "deepseek-chat")
    s!"finite plan requested model: got {repr (Llm.DeepSeek.requestedModel finitePlan)}"
  ensure (Llm.DeepSeek.upstreamModel finitePlan == "deepseek-chat")
    s!"finite plan upstream model: got {repr (Llm.DeepSeek.upstreamModel finitePlan)}"
  ensure (Llm.DeepSeek.mode finitePlan == .finite)
    s!"finite plan mode: got {repr (Llm.DeepSeek.mode finitePlan)}"
  ensure (Llm.DeepSeek.usageRole finitePlan == .owner)
    s!"finite plan usage role: got {repr (Llm.DeepSeek.usageRole finitePlan)}"
  ensure (Llm.DeepSeek.bodyBytesCount finitePlan == finiteBody.toUTF8.size)
    s!"finite plan body byte count: got {Llm.DeepSeek.bodyBytesCount finitePlan}, expected {finiteBody.toUTF8.size}"
  ensure (Origin.render (Llm.DeepSeek.origin finitePlan) == "https://api.deepseek.com")
    s!"finite plan origin: got {repr (Origin.render (Llm.DeepSeek.origin finitePlan))}"
  ensure (Llm.DeepSeek.apiVersion finitePlan == some "2024-01-01")
    s!"finite plan api version: got {repr (Llm.DeepSeek.apiVersion finitePlan)}"
  ensure (credentialRefLabel (Llm.DeepSeek.credentialRef finitePlan) == "env:DEEPSEEK_PROD_KEY")
    s!"finite plan credential ref: got {repr (credentialRefLabel (Llm.DeepSeek.credentialRef finitePlan))}"

  let streamBody := "{\"model\":\"deepseek-reasoner\",\"stream\":true,\"messages\":[{}]}"
  let streamRequest ← admitBody streamBody
  let streamPlan ← expectPlan "stream plan"
    (Llm.DeepSeek.plan registry streamRequest)
  ensure (Llm.DeepSeek.summary streamPlan == Llm.Request.summary streamRequest)
    "stream plan summary does not equal Request.summary request"
  ensure (DeploymentId.value (Llm.DeepSeek.deploymentId streamPlan) == "relay")
    s!"stream plan deployment id: got {repr (DeploymentId.value (Llm.DeepSeek.deploymentId streamPlan))}"
  ensure (Llm.DeepSeek.requestedModel streamPlan == "deepseek-reasoner")
    s!"stream plan requested model: got {repr (Llm.DeepSeek.requestedModel streamPlan)}"
  ensure (Llm.DeepSeek.upstreamModel streamPlan == "deepseek-reasoner")
    s!"stream plan upstream model: got {repr (Llm.DeepSeek.upstreamModel streamPlan)}"
  ensure (Llm.DeepSeek.mode streamPlan == .stream)
    s!"stream plan mode: got {repr (Llm.DeepSeek.mode streamPlan)}"
  ensure (Llm.DeepSeek.usageRole streamPlan == .relay)
    s!"stream plan usage role: got {repr (Llm.DeepSeek.usageRole streamPlan)}"
  ensure (Llm.DeepSeek.bodyBytesCount streamPlan == streamBody.toUTF8.size)
    s!"stream plan body byte count: got {Llm.DeepSeek.bodyBytesCount streamPlan}, expected {streamBody.toUTF8.size}"
  ensure (Origin.render (Llm.DeepSeek.origin streamPlan) == "https://api.deepseek.com:8443")
    s!"stream plan origin: got {repr (Origin.render (Llm.DeepSeek.origin streamPlan))}"
  ensure (Llm.DeepSeek.apiVersion streamPlan == none)
    s!"stream plan api version: got {repr (Llm.DeepSeek.apiVersion streamPlan)}"
  ensure (credentialRefLabel (Llm.DeepSeek.credentialRef streamPlan) == "ref-relay")
    s!"stream plan credential ref: got {repr (credentialRefLabel (Llm.DeepSeek.credentialRef streamPlan))}"

  IO.println "C4e: PASS"
