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

def requireOrigin (text : String) : IO Origin := do
  match Origin.ofString text with
  | .ok origin => pure origin
  | .error e =>
      throw <| IO.userError
        s!"origin fixture {repr text}: rejected as {e.code.wireName} param {repr e.param}"

def requireCredentialRef (label : String) : IO CredentialRef := do
  match CredentialRef.ofString label with
  | .ok ref => pure ref
  | .error e =>
      throw <| IO.userError
        s!"credential reference fixture {repr label}: rejected as {e.code.wireName} param {repr e.param}"

def main : IO Unit := do
  -- Deployment identifiers.
  match DeploymentId.ofString "deploy-1" with
  | .error e =>
      throw <| IO.userError
        s!"deployment id deploy-1: rejected as {e.code.wireName} param {repr e.param}"
  | .ok id =>
      ensure (DeploymentId.value id == "deploy-1")
        s!"deployment id value: got {repr (DeploymentId.value id)}"

  let longId := String.ofList (List.replicate 65 'a')
  for bad in ["", "bad id", "bad/id", longId, "déploy"] do
    expectRefusal s!"deployment id {repr bad}" (DeploymentId.ofString bad)
      .invalidParameter (some "id")

  -- Credential reference labels.
  match CredentialRef.ofString "env:DEEPSEEK_PROD_KEY" with
  | .error e =>
      throw <| IO.userError
        s!"credential reference env:DEEPSEEK_PROD_KEY: rejected as {e.code.wireName} param {repr e.param}"
  | .ok ref =>
      ensure (credentialRefLabel ref == "env:DEEPSEEK_PROD_KEY")
        s!"credential reference label: got {repr (credentialRefLabel ref)}"

  let longRef := String.ofList (List.replicate 129 'a')
  for bad in ["", "has space", "line\nbreak", "ref-é", longRef] do
    expectRefusal s!"credential reference {repr bad}" (CredentialRef.ofString bad)
      .invalidCredentialRef (some "credentialRef")

  -- API version validation at registry construction.
  let id ←
    match DeploymentId.ofString "api-version" with
    | .ok id => pure id
    | .error e =>
        throw <| IO.userError
          s!"deployment id fixture api-version: rejected as {e.code.wireName}"
  let origin ← requireOrigin "https://api.deepseek.com"
  let ref ← requireCredentialRef "env:DEEPSEEK_PROD_KEY"
  let mk (version : Option String) : Deployment := {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "deepseek-chat"
    upstreamModel := none
    origin := origin
    apiVersion := version
    credentialRef := ref
    usageRole := .owner
  }

  let longVersion65 := String.ofList (List.replicate 65 'a')
  let longVersion64 := String.ofList (List.replicate 64 'a')
  for (name, version) in
      [("empty", some ""), ("spaced", some "bad version"), ("65 bytes", some longVersion65)] do
    expectRefusal s!"apiVersion {name}" (DeploymentRegistry.ofList [mk version])
      .invalidApiVersion (some "apiVersion")

  for (name, version) in
      [("64 bytes", some longVersion64), ("date", some "2024-01-01"), ("absent", none)] do
    match DeploymentRegistry.ofList [mk version] with
    | .ok registry =>
        ensure (DeploymentRegistry.size registry == 1)
          s!"apiVersion {name}: expected registry size 1, got {DeploymentRegistry.size registry}"
    | .error e =>
        throw <| IO.userError
          s!"apiVersion {name}: expected ok, got {e.code.wireName} param {repr e.param}"

  IO.println "C4b: PASS"
