import Llm

open Llm
open Llm.Error
open Llm.Limits
open Llm.Deployment

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def expectRefusal {α : Type} (name : String) (res : Except Error α)
    (code : ErrorCode) (param : Option String := none) : IO Unit := do
  match res with
  | .ok _ =>
      throw <| IO.userError
        s!"{name}: expected {code.wireName} param {repr param}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected code {code.wireName}, got {e.code.wireName}"
      ensure (e.param == param)
        s!"{name}: expected param {repr param}, got {repr e.param}"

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

def makeDeployment (idText : String) (requestedModel : String)
    (upstreamModel : Option String) : IO Deployment := do
  let id ← requireDeploymentId idText
  let origin ← requireOrigin "https://api.deepseek.com"
  let credentialRef ← requireCredentialRef "ref-c4f"
  pure {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := requestedModel
    upstreamModel := upstreamModel
    origin := origin
    apiVersion := none
    credentialRef := credentialRef
    usageRole := .owner
  }

def bodyFor (model : String) : String :=
  "{\"model\":\"" ++ model ++ "\",\"messages\":[{}]}"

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
  let noneModel ← makeDeployment "none-model" "model-none" none
  let equalModel ← makeDeployment "equal-model" "model-equal" (some "model-equal")
  let differModel ← makeDeployment "differ-model" "model-requested" (some "model-upstream")
  let registry ←
    match DeploymentRegistry.ofList [noneModel, equalModel, differModel] with
    | .ok registry => pure registry
    | .error e =>
        throw <| IO.userError
          s!"registry: expected ok, got {e.code.wireName} param {repr e.param}"

  let requestedNone ← admitBody (bodyFor "model-none")
  let planNone ← expectPlan "model-none" (Llm.DeepSeek.plan registry requestedNone)
  ensure (Llm.DeepSeek.upstreamModel planNone == "model-none")
    s!"model-none upstream model: got {repr (Llm.DeepSeek.upstreamModel planNone)}"

  let requestedEqual ← admitBody (bodyFor "model-equal")
  let planEqual ← expectPlan "model-equal" (Llm.DeepSeek.plan registry requestedEqual)
  ensure (Llm.DeepSeek.upstreamModel planEqual == "model-equal")
    s!"model-equal upstream model: got {repr (Llm.DeepSeek.upstreamModel planEqual)}"

  let requestedDiffer ← admitBody (bodyFor "model-requested")
  expectRefusal "model-requested differing upstream"
    (Llm.DeepSeek.plan registry requestedDiffer) .modelRewriteUnsupported none

  let requestedAbsent ← admitBody (bodyFor "model-absent")
  expectRefusal "model-absent"
    (Llm.DeepSeek.plan registry requestedAbsent) .deploymentNotFound none

  let requestedUpstream ← admitBody (bodyFor "model-upstream")
  expectRefusal "model-upstream is not a requested-model key"
    (Llm.DeepSeek.plan registry requestedUpstream) .deploymentNotFound none

  IO.println "C4f: PASS"
