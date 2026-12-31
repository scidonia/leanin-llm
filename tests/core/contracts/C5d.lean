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
  let body :=
    "{\"zeta\":1,\"messages\":[{\"role\":\"user\",\"content\":\"héllo-😀\"}],\"extra_extension\":{\"note\":\"héllo\"},\"model\":\"deepseek-chat\"} \n"
  ensure (body.length != body.toUTF8.size)
    s!"fixture must have differing character and UTF-8 byte counts: chars {body.length}, bytes {body.toUTF8.size}"
  let id ← expectOk "deployment id" (DeploymentId.ofString "deploy-c5d")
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
  let originalBytes := body.toUTF8
  let input : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := originalBytes
    nativeHeaders := []
  }
  let request ← expectOk "admission" (Llm.Request.admit RequestLimits.default input)
  let plan ← expectOk "plan" (Llm.DeepSeek.plan registry request)
  let credential ← expectOk "credential"
    (Llm.DeepSeek.Credential.ofSecret "sk-synthetic-body-check")
  let upstream ← expectOk "build"
    (Llm.DeepSeek.buildUpstreamRequest plan credential)

  let returned := Llm.Request.bodyBytes upstream
  ensure (returned == originalBytes)
    s!"body bytes differ from admitted input bytes: returned {returned.size} bytes, input {originalBytes.size} bytes"
  ensure (returned.size == originalBytes.size)
    s!"body byte size: got {returned.size}, expected {originalBytes.size}"
  ensure (returned.size != body.length)
    s!"body byte size {returned.size} equals character count {body.length}"
  let headers := Llm.Request.headers upstream
  ensure (headerValue? headers "Content-Length" == some (toString originalBytes.size))
    s!"Content-Length: got {repr (headerValue? headers "Content-Length")}, expected {repr (some (toString originalBytes.size))}"
  ensure (Llm.DeepSeek.bodyBytesCount plan == originalBytes.size)
    s!"plan bodyBytesCount: got {Llm.DeepSeek.bodyBytesCount plan}, expected {originalBytes.size}"

  IO.println "C5d: PASS"
