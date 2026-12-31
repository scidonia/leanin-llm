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

def headerValue? (headers : List (String × String)) (name : String) : Option String :=
  match headers.find? (fun (headerName, _) => headerName == name) with
  | some (_, value) => some value
  | none => none

def main : IO Unit := do
  let id ← expectOk "deployment id" (DeploymentId.ofString "deploy-c5b")
  let origin ← expectOk "origin" (Origin.ofString "https://api.deepseek.com")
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

  let streamBody :=
    "{\"messages\":[{\"role\":\"user\",\"content\":\"héllo-😀\"}],\"stream\":true,\"model\":\"deepseek-chat\"}\n "
  let finiteBody := "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"

  let streamInput : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := streamBody.toUTF8
    nativeHeaders := []
  }
  let finiteInput : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := finiteBody.toUTF8
    nativeHeaders := []
  }
  let streamRequest ← expectOk "stream admission"
    (Llm.Request.admit RequestLimits.default streamInput)
  let finiteRequest ← expectOk "finite admission"
    (Llm.Request.admit RequestLimits.default finiteInput)
  let streamPlan ← expectOk "stream plan" (Llm.DeepSeek.plan registry streamRequest)
  let finitePlan ← expectOk "finite plan" (Llm.DeepSeek.plan registry finiteRequest)
  let credential ← expectOk "credential"
    (Llm.DeepSeek.Credential.ofSecret "sk-synthetic-beta-2")
  let streamUpstream ← expectOk "stream build"
    (Llm.DeepSeek.buildUpstreamRequest streamPlan credential)
  let finiteUpstream ← expectOk "finite build"
    (Llm.DeepSeek.buildUpstreamRequest finitePlan credential)

  ensure (Llm.DeepSeek.mode finitePlan == .finite)
    s!"finite mode: got {repr (Llm.DeepSeek.mode finitePlan)}"
  ensure (Llm.DeepSeek.mode streamPlan == .stream)
    s!"stream mode: got {repr (Llm.DeepSeek.mode streamPlan)}"

  let finiteHeaders := Llm.Request.headers finiteUpstream
  let streamHeaders := Llm.Request.headers streamUpstream
  let expectedFinite : List (String × String) := [
    ("Host", "api.deepseek.com"),
    ("Authorization", "Bearer sk-synthetic-beta-2"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString finiteBody.toUTF8.size),
    ("Accept", "application/json")
  ]
  let expectedStream : List (String × String) := [
    ("Host", "api.deepseek.com"),
    ("Authorization", "Bearer sk-synthetic-beta-2"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString streamBody.toUTF8.size),
    ("Accept", "text/event-stream")
  ]
  ensure (finiteHeaders == expectedFinite)
    s!"finite headers mismatch: got {repr finiteHeaders}, expected {repr expectedFinite}"
  ensure (streamHeaders == expectedStream)
    s!"stream headers mismatch: got {repr streamHeaders}, expected {repr expectedStream}"

  for (name, upstream) in [("finite", finiteUpstream), ("stream", streamUpstream)] do
    ensure (Llm.Request.method upstream == "POST")
      s!"{name} method: got {repr (Llm.Request.method upstream)}"
    ensure (Llm.Request.origin upstream == "https://api.deepseek.com")
      s!"{name} origin: got {repr (Llm.Request.origin upstream)}"
    ensure (Llm.Request.path upstream == "/chat/completions")
      s!"{name} path: got {repr (Llm.Request.path upstream)}"
    ensure (Llm.Request.query upstream == none)
      s!"{name} query: got {repr (Llm.Request.query upstream)}"
    ensure ((Llm.Request.headers upstream).length == 5)
      s!"{name} header count: got {(Llm.Request.headers upstream).length}"

  for name in ["Host", "Authorization", "Content-Type"] do
    ensure (headerValue? finiteHeaders name == headerValue? streamHeaders name)
      s!"header {repr name} differs across modes: finite {repr (headerValue? finiteHeaders name)}, stream {repr (headerValue? streamHeaders name)}"
  ensure (headerValue? finiteHeaders "Accept" != headerValue? streamHeaders "Accept")
    s!"Accept header did not differ across modes: got {repr (headerValue? finiteHeaders "Accept")}"
  ensure (headerValue? finiteHeaders "Accept" == some "application/json")
    s!"finite Accept: got {repr (headerValue? finiteHeaders "Accept")}"
  ensure (headerValue? streamHeaders "Accept" == some "text/event-stream")
    s!"stream Accept: got {repr (headerValue? streamHeaders "Accept")}"
  ensure (headerValue? finiteHeaders "Content-Length" == some (toString finiteBody.toUTF8.size))
    s!"finite Content-Length: got {repr (headerValue? finiteHeaders "Content-Length")}"
  ensure (headerValue? streamHeaders "Content-Length" == some (toString streamBody.toUTF8.size))
    s!"stream Content-Length: got {repr (headerValue? streamHeaders "Content-Length")}"

  IO.println "C5b: PASS"
