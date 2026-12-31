import Llm

open Llm
open Llm.Error
open Llm.Deployment

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def requireProvider (name : String) : IO ProviderId := do
  match ProviderId.ofString name with
  | .ok provider => pure provider
  | .error e =>
      throw <| IO.userError
        s!"provider fixture {repr name}: rejected as {e.code.wireName} param {repr e.param}"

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

def makeDeployment (idText : String) (provider : ProviderId) (operation : Operation)
    (requestedModel : String) (upstreamModel : Option String) : IO Deployment := do
  let id ← requireDeploymentId idText
  let origin ← requireOrigin "https://api.deepseek.com"
  let credentialRef ← requireCredentialRef "ref-c4d"
  pure {
    id := id
    provider := provider
    operation := operation
    requestedModel := requestedModel
    upstreamModel := upstreamModel
    origin := origin
    apiVersion := none
    credentialRef := credentialRef
    usageRole := .owner
  }

def expectLookup (name : String) (res : Option Deployment)
    (expectedId : String) : IO Unit := do
  match res with
  | none => throw <| IO.userError s!"{name}: expected deployment {expectedId}, got none"
  | some deployment =>
      ensure (DeploymentId.value deployment.id == expectedId)
        s!"{name}: got deployment {repr (DeploymentId.value deployment.id)}, expected {repr expectedId}"

def expectNone (name : String) (res : Option Deployment) : IO Unit := do
  match res with
  | none => pure ()
  | some deployment =>
      throw <| IO.userError
        s!"{name}: expected none, got deployment {repr (DeploymentId.value deployment.id)}"

def main : IO Unit := do
  let providerOther ← requireProvider "other"
  let one ← makeDeployment "one" ProviderId.deepSeek .chatCompletions
    "deepseek-chat" none
  let three ← makeDeployment "three" ProviderId.deepSeek .chatCompletions
    "deepseek-reasoner" none
  let four ← makeDeployment "four" ProviderId.deepSeek .responses
    "deepseek-chat" none
  let five ← makeDeployment "five" providerOther .chatCompletions
    "deepseek-chat" none
  let rewrite ← makeDeployment "rewrite" ProviderId.deepSeek .chatCompletions
    "requested-model" (some "upstream-model")

  let registry ←
    match DeploymentRegistry.ofList [one, three, four, five, rewrite] with
    | .ok registry => pure registry
    | .error e =>
        throw <| IO.userError
          s!"lookup registry: expected ok, got {e.code.wireName} param {repr e.param}"

  expectLookup "deepseek chatCompletions deepseek-chat"
    (DeploymentRegistry.lookup registry ProviderId.deepSeek .chatCompletions "deepseek-chat") "one"
  expectLookup "deepseek chatCompletions deepseek-reasoner"
    (DeploymentRegistry.lookup registry ProviderId.deepSeek .chatCompletions "deepseek-reasoner") "three"
  expectLookup "deepseek responses deepseek-chat"
    (DeploymentRegistry.lookup registry ProviderId.deepSeek .responses "deepseek-chat") "four"
  expectLookup "other chatCompletions deepseek-chat"
    (DeploymentRegistry.lookup registry providerOther .chatCompletions "deepseek-chat") "five"
  expectNone "unknown model"
    (DeploymentRegistry.lookup registry ProviderId.deepSeek .chatCompletions "unknown-model")
  expectNone "wrong operation messages"
    (DeploymentRegistry.lookup registry ProviderId.deepSeek .messages "deepseek-chat")
  expectNone "wrong provider"
    (DeploymentRegistry.lookup registry providerOther .chatCompletions "deepseek-reasoner")
  expectNone "upstream model is never a selector"
    (DeploymentRegistry.lookup registry ProviderId.deepSeek .chatCompletions "upstream-model")
  expectLookup "requested model selects rewrite"
    (DeploymentRegistry.lookup registry ProviderId.deepSeek .chatCompletions "requested-model") "rewrite"

  IO.println "C4d: PASS"
