import Llm

open Llm
open Llm.Error
open Llm.Limits
open Llm.Deployment

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def main : IO Unit := do
  let body := "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"
  let input : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := body.toUTF8
    nativeHeaders := []
  }
  let request ←
    match Llm.Request.admit RequestLimits.default input with
    | .ok request => pure request
    | .error e => throw <| IO.userError s!"admission failed: {e.code.wireName}"
  let id ←
    match DeploymentId.ofString "opaque-one" with
    | .ok id => pure id
    | .error e => throw <| IO.userError s!"deployment id rejected: {e.code.wireName}"
  let origin ←
    match Origin.ofString "https://api.deepseek.com" with
    | .ok origin => pure origin
    | .error e => throw <| IO.userError s!"origin rejected: {e.code.wireName}"
  let ref ←
    match CredentialRef.ofString "env:DEEPSEEK_PROD_KEY" with
    | .ok ref => pure ref
    | .error e => throw <| IO.userError s!"credential ref rejected: {e.code.wireName}"
  let deployment : Deployment := {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "deepseek-chat"
    upstreamModel := none
    origin := origin
    apiVersion := none
    credentialRef := ref
    usageRole := .owner
  }
  let registry ←
    match DeploymentRegistry.ofList [deployment] with
    | .ok registry => pure registry
    | .error e => throw <| IO.userError s!"registry rejected: {e.code.wireName}"
  let plan ←
    match Llm.DeepSeek.plan registry request with
    | .ok plan => pure plan
    | .error e => throw <| IO.userError s!"plan rejected: {e.code.wireName}"
  let credential ←
    match Llm.DeepSeek.Credential.ofSecret "sk-synthetic-positive-control" with
    | .ok credential => pure credential
    | .error e => throw <| IO.userError s!"credential rejected: {e.code.wireName}"
  let upstream ←
    match Llm.DeepSeek.buildUpstreamRequest plan credential with
    | .ok upstream => pure upstream
    | .error e => throw <| IO.userError s!"upstream rejected: {e.code.wireName}"
  ensure (Llm.Request.method upstream == "POST") "upstream method"
  ensure (Llm.Request.origin upstream == "https://api.deepseek.com") "upstream origin"
  ensure (Llm.Request.path upstream == "/chat/completions") "upstream path"
  ensure (Llm.Request.query upstream == none) "upstream query"
  ensure ((Llm.Request.headers upstream).length == 5) "upstream header count"
  ensure (Llm.Request.bodyBytes upstream == body.toUTF8) "upstream body bytes"
  IO.println "opaque-ok"
