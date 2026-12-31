import Llm

open Llm
open Llm.Error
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
    (requestedModel : String) (upstreamModel : Option String) (originText : String)
    (apiVersion : Option String) (refLabel : String) (role : UsageRole) : IO Deployment := do
  let id ← requireDeploymentId idText
  let origin ← requireOrigin originText
  let credentialRef ← requireCredentialRef refLabel
  pure {
    id := id
    provider := provider
    operation := operation
    requestedModel := requestedModel
    upstreamModel := upstreamModel
    origin := origin
    apiVersion := apiVersion
    credentialRef := credentialRef
    usageRole := role
  }

def main : IO Unit := do
  let providerOther ← requireProvider "other"

  let one ← makeDeployment "one" ProviderId.deepSeek .chatCompletions
    "deepseek-chat" none "https://api.deepseek.com" (some "2024-01-01")
    "env:DEEPSEEK_PROD_KEY" .owner
  let two ← makeDeployment "two" ProviderId.deepSeek .chatCompletions
    "deepseek-chat" (some "deepseek-chat") "https://api.deepseek.com:8443" none
    "ref-two" .relay
  let three ← makeDeployment "three" ProviderId.deepSeek .chatCompletions
    "deepseek-reasoner" none "https://api.deepseek.com" none "ref-three" .owner
  let four ← makeDeployment "four" ProviderId.deepSeek .responses
    "deepseek-chat" none "https://api.deepseek.com" none "ref-four" .owner
  let five ← makeDeployment "five" providerOther .chatCompletions
    "deepseek-chat" none "https://api.deepseek.com" none "ref-five" .owner

  expectRefusal "duplicate pair [one, two]"
    (DeploymentRegistry.ofList [one, two]) .duplicateDeployment none
  expectRefusal "duplicate pair [one, three, two]"
    (DeploymentRegistry.ofList [one, three, two]) .duplicateDeployment none

  match DeploymentRegistry.ofList [one, three, four, five] with
  | .error e =>
      throw <| IO.userError
        s!"distinct-key registry: expected ok, got {e.code.wireName} param {repr e.param}"
  | .ok registry =>
      ensure (DeploymentRegistry.size registry == 4)
        s!"registry size: got {DeploymentRegistry.size registry}, expected 4"
      let ids := (DeploymentRegistry.entries registry).map
        (fun deployment => DeploymentId.value deployment.id)
      ensure (ids == ["one", "three", "four", "five"])
        s!"entries order: got {repr ids}, expected [\"one\", \"three\", \"four\", \"five\"]"

  IO.println "C4c: PASS"
