import Llm

open Llm
open Llm.Error
open Llm.Limits
open Llm.Deployment

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def expectOk {α : Type} (name : String) (res : Except Error α) : IO α := do
  match res with
  | .ok value => pure value
  | .error e =>
      throw <| IO.userError
        s!"{name}: expected ok, got {e.code.wireName} param {repr e.param}"

def aliasAccess (u : Llm.DeepSeek.UpstreamRequest) : String × String :=
  (Llm.Request.method u, Llm.Request.path u)

def main : IO Unit := do
  let body :=
    "{\"model\":\"deepseek-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"héllo-😀\"}]} \n"
  let id ← expectOk "deployment id" (DeploymentId.ofString "deploy-c5g")
  let origin ← expectOk "origin" (Origin.ofString "https://api.deepseek.com:8443")
  let credentialRef ← expectOk "credential ref"
    (CredentialRef.ofString "env:DEEPSEEK_PROD_KEY")
  let deployment : Deployment := {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "deepseek-chat"
    upstreamModel := none
    origin := origin
    apiVersion := none
    credentialRef := credentialRef
    usageRole := .owner
  }
  let registry ← expectOk "registry" (DeploymentRegistry.ofList [deployment])
  let input : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := body.toUTF8
    nativeHeaders := []
  }
  let request ← expectOk "admission" (Llm.Request.admit RequestLimits.default input)
  let plan ← expectOk "plan" (Llm.DeepSeek.plan registry request)
  let credential ← expectOk "credential"
    (Llm.DeepSeek.Credential.ofSecret "sk-synthetic-gamma-3")

  let built ← expectOk "build" (Llm.DeepSeek.buildUpstreamRequest plan credential)
  ensure (Llm.Request.method built == "POST")
    s!"built method: got {repr (Llm.Request.method built)}"
  ensure (Llm.Request.origin built == "https://api.deepseek.com:8443")
    s!"built origin: got {repr (Llm.Request.origin built)}"
  ensure (Llm.Request.path built == "/chat/completions")
    s!"built path: got {repr (Llm.Request.path built)}"
  ensure (Llm.Request.query built == none)
    s!"built query: got {repr (Llm.Request.query built)}"
  let expectedHeaders : List (String × String) := [
    ("Host", "api.deepseek.com:8443"),
    ("Authorization", "Bearer sk-synthetic-gamma-3"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString body.toUTF8.size),
    ("Accept", "application/json")
  ]
  ensure (Llm.Request.headers built == expectedHeaders)
    s!"built headers: got {repr (Llm.Request.headers built)}, expected {repr expectedHeaders}"
  ensure (Llm.Request.bodyBytes built == body.toUTF8)
    "built body bytes differ from admitted bytes"

  let direct ← expectOk "direct assembly"
    (Llm.Request.assembleUpstream plan "/custom/path" (some "a=1")
      [("X-Custom", "value")])
  ensure (Llm.Request.method direct == "POST")
    s!"direct method: got {repr (Llm.Request.method direct)}"
  ensure (Llm.Request.origin direct == "https://api.deepseek.com:8443")
    s!"direct origin: got {repr (Llm.Request.origin direct)}"
  ensure (Llm.Request.path direct == "/custom/path")
    s!"direct path: got {repr (Llm.Request.path direct)}"
  ensure (Llm.Request.query direct == some "a=1")
    s!"direct query: got {repr (Llm.Request.query direct)}"
  ensure (Llm.Request.headers direct == [("X-Custom", "value")])
    s!"direct headers: got {repr (Llm.Request.headers direct)}"
  ensure (Llm.Request.bodyBytes direct == body.toUTF8)
    "direct body bytes differ from admitted bytes"

  ensure (aliasAccess built == ("POST", "/chat/completions"))
    s!"alias-typed built access: got {repr (aliasAccess built)}"
  ensure (aliasAccess direct == ("POST", "/custom/path"))
    s!"alias-typed direct access: got {repr (aliasAccess direct)}"

  for (name, upstream) in [("built", built), ("direct", direct)] do
    ensure (Llm.Request.method upstream == Llm.Request.method upstream
        && Llm.Request.origin upstream == Llm.Request.origin upstream
        && Llm.Request.path upstream == Llm.Request.path upstream
        && Llm.Request.query upstream == Llm.Request.query upstream
        && Llm.Request.headers upstream == Llm.Request.headers upstream
        && Llm.Request.bodyBytes upstream == Llm.Request.bodyBytes upstream)
      s!"{name} repeated accessor reads differed"

  IO.println "C5g: PASS"
