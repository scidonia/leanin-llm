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

def expectRefusal {α : Type} (name : String) (res : Except Error α)
    (code : ErrorCode) (param : Option String := none) : IO Error := do
  match res with
  | .ok _ =>
      throw <| IO.userError
        s!"{name}: expected {code.wireName} param {repr param}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected code {code.wireName}, got {e.code.wireName}"
      ensure (e.param == param)
        s!"{name}: expected param {repr param}, got {repr e.param}"
      pure e

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def main : IO Unit := do
  let body := "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"
  let id ← expectOk "deployment id" (DeploymentId.ofString "deploy-c5f")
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
  let input : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := body.toUTF8
    nativeHeaders := []
  }
  let request ← expectOk "admission" (Llm.Request.admit RequestLimits.default input)
  let plan ← expectOk "plan" (Llm.DeepSeek.plan registry request)

  let mut envelopes : List String := []

  let badNames := ["", "Bad Name", "X\r\nInject", "X:Y", "X\tY", "hé"]
  for badName in badNames do
    let e ← expectRefusal s!"header name {repr badName}"
      (Llm.Request.assembleUpstream plan "/p" none [(badName, "v")])
      .invalidHeaderValue (some "headerName")
    envelopes := ErrorResponse.render (ErrorResponse.ofError e) :: envelopes

  let nulValue := "v" ++ String.ofList [Char.ofNat 0] ++ "x"
  let ctlValue := "v" ++ String.ofList [Char.ofNat 7] ++ "x"
  let oversizeValue := String.ofList (List.replicate 8193 'a')
  let badValues := ["v\r\nX-Evil: 1", "v\n", "v\r", nulValue, ctlValue, "value-é",
    oversizeValue]
  for badValue in badValues do
    let e ← expectRefusal s!"header value {repr badValue}"
      (Llm.Request.assembleUpstream plan "/p" none [("X-Test", badValue)])
      .invalidHeaderValue (some "X-Test")
    envelopes := ErrorResponse.render (ErrorResponse.ofError e) :: envelopes

  let tooManyHeaders := (List.range 129).map (fun i => ("X-" ++ toString i, "v"))
  let manyError ← expectRefusal "129 headers"
    (Llm.Request.assembleUpstream plan "/p" none tooManyHeaders)
    .invalidHeaderValue (some "headers")
  envelopes := ErrorResponse.render (ErrorResponse.ofError manyError) :: envelopes

  for (name, value) in [("X-OK", "a\tb"), ("X-OK", "a b")] do
    let upstream ← expectOk s!"control header {repr (name, value)}"
      (Llm.Request.assembleUpstream plan "/p" none [(name, value)])
    ensure (Llm.Request.Generic.headers upstream == [(name, value)])
      s!"control header {repr (name, value)} not returned: got {repr (Llm.Request.Generic.headers upstream)}"

  let badPaths := ["", "chat/completions", "/chat completions", "/chat\r\nX: y",
    "/chat?x=1", "/chat#frag"]
  for badPath in badPaths do
    let e ← expectRefusal s!"path {repr badPath}"
      (Llm.Request.assembleUpstream plan badPath none [])
      .invalidParameter (some "path")
    envelopes := ErrorResponse.render (ErrorResponse.ofError e) :: envelopes

  let badQueries := ["", "a b", "a\r\nb", "a#b"]
  for badQuery in badQueries do
    let e ← expectRefusal s!"query {repr badQuery}"
      (Llm.Request.assembleUpstream plan "/p" (some badQuery) [])
      .invalidParameter (some "query")
    envelopes := ErrorResponse.render (ErrorResponse.ofError e) :: envelopes

  let nulSecret := "abc" ++ String.ofList [Char.ofNat 0] ++ "def"
  let belSecret := "abc" ++ String.ofList [Char.ofNat 7] ++ "def"
  let delSecret := "abc" ++ String.ofList [Char.ofNat 127] ++ "def"
  let badSecrets := ["", "has space", "line\nbreak", "carriage\rreturn", "tab\tsecret",
    nulSecret, belSecret, delSecret, "secret-é"]
  for badSecret in badSecrets do
    let e ← expectRefusal s!"credential {repr badSecret}"
      (Llm.DeepSeek.Credential.ofSecret badSecret) .invalidCredential none
    envelopes := ErrorResponse.render (ErrorResponse.ofError e) :: envelopes

  let leakSecret := "sk-synthetic-secret-leak-7f2"
  let credential ← expectOk "valid credential"
    (Llm.DeepSeek.Credential.ofSecret leakSecret)
  let authValue := Llm.DeepSeek.Credential.authorizationHeaderValue credential
  ensure (authValue == "Bearer " ++ leakSecret)
    s!"authorization header value: got {repr authValue}, expected {repr ("Bearer " ++ leakSecret)}"

  let rawInjected := "v\r\nX-Evil: 1"
  ensure (containsSubstr rawInjected "X-Evil" && containsSubstr rawInjected "\r")
    "injection detector control failed on raw injected value"
  ensure (containsSubstr leakSecret leakSecret)
    "secret detector control failed on raw secret"
  ensure (containsSubstr authValue leakSecret)
    "secret detector control failed on authorization header value"

  for envelope in envelopes do
    ensure (!containsSubstr envelope "X-Evil" && !containsSubstr envelope "\r")
      s!"injection leaked into refusal envelope {repr envelope}"
    ensure (!containsSubstr envelope leakSecret)
      s!"secret leaked into refusal envelope {repr envelope}"

  IO.println "C5f: PASS"
