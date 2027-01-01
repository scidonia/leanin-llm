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

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def main : IO Unit := do
  let body :=
    "{\"zeta\":1,\"messages\":[{\"role\":\"user\",\"content\":\"héllo-😀\"}],\"model\":\"deepseek-chat\"} \n"
  let id ← expectOk "deployment id" (DeploymentId.ofString "deploy-c5a")
  let origin ← expectOk "origin" (Origin.ofString "https://api.deepseek.com:8443")
  let apiVersion := "2024-01-01"
  let credentialRef ← expectOk "credential ref"
    (CredentialRef.ofString "env:DEEPSEEK_PROD_KEY")
  let deployment : Deployment := {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "deepseek-chat"
    upstreamModel := none
    origin := origin
    apiVersion := some apiVersion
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
    (Llm.DeepSeek.Credential.ofSecret "sk-synthetic-alpha-1")
  let upstream ← expectOk "build"
    (Llm.DeepSeek.buildUpstreamRequest plan credential)

  ensure (Llm.Request.method upstream == "POST")
    s!"method: got {repr (Llm.Request.method upstream)}"
  ensure (Llm.Request.origin upstream == "https://api.deepseek.com:8443")
    s!"origin: got {repr (Llm.Request.origin upstream)}"
  ensure (Llm.Request.path upstream == "/chat/completions")
    s!"path: got {repr (Llm.Request.path upstream)}"
  ensure (Llm.Request.query upstream == none)
    s!"query: got {repr (Llm.Request.query upstream)}"

  let headers := Llm.Request.headers upstream
  let expectedHeaders : List (String × String) := [
    ("Host", "api.deepseek.com:8443"),
    ("Authorization", "Bearer sk-synthetic-alpha-1"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString body.toUTF8.size),
    ("Accept", "application/json")
  ]
  ensure (headers == expectedHeaders)
    s!"headers mismatch: got {repr headers}, expected {repr expectedHeaders}"

  let names := headers.map (fun (name, _) => name)
  ensure (names.length == 5)
    s!"header count: got {names.length}"
  ensure (names.eraseDups.length == 5)
    s!"distinct header names: got {repr names.eraseDups}"
  for expectedName in ["Host", "Authorization", "Content-Type", "Content-Length", "Accept"] do
    ensure (names.contains expectedName)
      s!"missing header name {repr expectedName}: got {repr names}"

  ensure (containsSubstr apiVersion "2024-01-01")
    s!"affirmative control failed: {repr apiVersion}"
  ensure (containsSubstr (Origin.render origin) "https://"
      && containsSubstr (Origin.render origin) "/")
    s!"affirmative control failed: {repr (Origin.render origin)}"
  ensure (containsSubstr (Llm.Request.path upstream) "/"
      && containsSubstr "application/json" "/")
    s!"affirmative control failed: {repr (Llm.Request.path upstream)}"
  for (name, value) in headers do
    ensure (!containsSubstr name "2024-01-01" && !containsSubstr value "2024-01-01")
      s!"api version leaked into header {repr (name, value)}"
    ensure (!containsSubstr name "https://" && !containsSubstr value "https://")
      s!"scheme leaked into header {repr (name, value)}"
    ensure (!containsSubstr name "/")
      s!"slash appeared in header name {repr name}"
    if name != "Content-Type" && name != "Accept" then
      ensure (!containsSubstr value "/")
        s!"slash appeared in header value {repr (name, value)}"
  let upstreamPath := Llm.Request.path upstream
  ensure (!containsSubstr upstreamPath "2024-01-01")
    s!"api version leaked into path {repr upstreamPath}"
  ensure (!containsSubstr upstreamPath "https://")
    s!"scheme leaked into path {repr upstreamPath}"
  match Llm.Request.query upstream with
  | none => pure ()
  | some query =>
      ensure (!containsSubstr query "2024-01-01" && !containsSubstr query "https://"
          && !containsSubstr query "/")
        s!"forbidden value in query {repr query}"

  IO.println "C5a: PASS"
