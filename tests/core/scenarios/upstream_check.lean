import Llm

open Llm.Error
open Llm.Limits
open Llm.Deployment

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def expectCode {α : Type} (name : String) (res : Except Error α)
    (code : ErrorCode) (param : Option String := none) : IO Unit := do
  match res with
  | .ok _ => throw <| IO.userError s!"{name}: expected {code.wireName}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected {code.wireName}, got {e.code.wireName}"
      ensure (e.param == param)
        s!"{name}: expected param {repr param}, got {repr e.param}"

def expectOk {α : Type} (name : String) (res : Except Error α) : IO α := do
  match res with
  | .ok value => pure value
  | .error e =>
      throw <| IO.userError s!"{name}: expected ok, got {e.code.wireName} param {repr e.param}"

def admitBody (body : String) : IO Llm.Request.ValidatedRequest := do
  let input : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := body.toUTF8
    nativeHeaders := []
  }
  expectOk "admission" (Llm.Request.admit RequestLimits.default input)

def makePlan (originText : String) (apiVersion : Option String) (body : String) :
    IO Llm.DeepSeek.ExchangePlan := do
  let id ← expectOk "deployment id" (DeploymentId.ofString "deploy-c5")
  let origin ← expectOk "origin" (Origin.ofString originText)
  let ref ← expectOk "credential ref" (CredentialRef.ofString "env:DEEPSEEK_PROD_KEY")
  let deployment : Deployment := {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "deepseek-chat"
    upstreamModel := none
    origin := origin
    apiVersion := apiVersion
    credentialRef := ref
    usageRole := .owner
  }
  let registry ← expectOk "registry" (DeploymentRegistry.ofList [deployment])
  let request ← admitBody body
  expectOk "plan" (Llm.DeepSeek.plan registry request)

def makeCredential (secret : String) : IO Llm.DeepSeek.Credential :=
  expectOk s!"credential {secret}" (Llm.DeepSeek.Credential.ofSecret secret)

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def headerValue? (headers : List (String × String)) (name : String) : Option String :=
  match headers.find? (fun (headerName, _) => headerName == name) with
  | some (_, value) => some value
  | none => none

def main : IO Unit := do
  -- Finite mode (stream omitted), trailing whitespace, UTF-8 content and member order.
  let finiteBody :=
    "{\"zeta\":1,\"messages\":[{\"role\":\"user\",\"content\":\"héllo-😀\"}],\"model\":\"deepseek-chat\"} \n"
  let finitePlan ← makePlan "https://api.deepseek.com:8443" (some "2024-01-01") finiteBody
  let credA ← makeCredential "sk-synthetic-alpha-1"
  let credB ← makeCredential "sk-synthetic-beta-2"
  let upFinite ← expectOk "finite upstream"
    (Llm.DeepSeek.buildUpstreamRequest finitePlan credA)
  ensure (Llm.Request.method upFinite == "POST") "finite method"
  ensure (Llm.Request.origin upFinite == "https://api.deepseek.com:8443") "finite origin"
  ensure (Llm.Request.path upFinite == "/chat/completions") "finite path"
  ensure (Llm.Request.query upFinite == none) "finite query none"
  let expectedFiniteHeaders : List (String × String) := [
    ("Host", "api.deepseek.com:8443"),
    ("Authorization", "Bearer sk-synthetic-alpha-1"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString finiteBody.toUTF8.size),
    ("Accept", "application/json")
  ]
  ensure (Llm.Request.headers upFinite == expectedFiniteHeaders)
    s!"finite headers mismatch: got {repr (Llm.Request.headers upFinite)}, expected {repr expectedFiniteHeaders}"
  ensure (Llm.Request.bodyBytes upFinite == finiteBody.toUTF8) "finite body bytes"
  ensure ((Llm.Request.bodyBytes upFinite).size == finiteBody.toUTF8.size)
    "finite body byte count"
  ensure (finiteBody.length != finiteBody.toUTF8.size) "finite body includes multi-byte UTF-8"
  let noVersionLeak := (Llm.Request.headers upFinite).any (fun (name, value) =>
    containsSubstr name "2024-01-01" || containsSubstr value "2024-01-01")
  ensure (!noVersionLeak) "apiVersion leaked into upstream headers"

  -- Stream mode, trailing whitespace and member order preserved.
  let streamBody :=
    "{\"messages\":[{\"role\":\"user\",\"content\":\"héllo-😀\"}],\"stream\":true,\"model\":\"deepseek-chat\"}\n "
  let streamPlan ← makePlan "https://api.deepseek.com" none streamBody
  let upStream ← expectOk "stream upstream"
    (Llm.DeepSeek.buildUpstreamRequest streamPlan credB)
  ensure (Llm.Request.method upStream == "POST") "stream method"
  ensure (Llm.Request.origin upStream == "https://api.deepseek.com") "stream origin"
  ensure (Llm.Request.path upStream == "/chat/completions") "stream path"
  ensure (Llm.Request.query upStream == none) "stream query none"
  let expectedStreamHeaders : List (String × String) := [
    ("Host", "api.deepseek.com"),
    ("Authorization", "Bearer sk-synthetic-beta-2"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString streamBody.toUTF8.size),
    ("Accept", "text/event-stream")
  ]
  ensure (Llm.Request.headers upStream == expectedStreamHeaders)
    s!"stream headers mismatch: got {repr (Llm.Request.headers upStream)}, expected {repr expectedStreamHeaders}"
  ensure (Llm.Request.bodyBytes upStream == streamBody.toUTF8) "stream body bytes"
  ensure ((Llm.Request.bodyBytes upStream).size == streamBody.toUTF8.size)
    "stream body byte count"

  -- Fresh builds: same credential repeats equal values; a different credential differs.
  let upFinite2 ← expectOk "finite upstream second call"
    (Llm.DeepSeek.buildUpstreamRequest finitePlan credA)
  ensure (Llm.Request.headers upFinite2 == Llm.Request.headers upFinite)
    "same credential headers differ across calls"
  ensure (Llm.Request.bodyBytes upFinite2 == Llm.Request.bodyBytes upFinite)
    "same credential body differs across calls"
  let upFiniteB ← expectOk "finite upstream different credential"
    (Llm.DeepSeek.buildUpstreamRequest finitePlan credB)
  ensure (Llm.Request.headers upFiniteB != Llm.Request.headers upFinite)
    "different credentials produced identical headers"
  ensure (headerValue? (Llm.Request.headers upFiniteB) "Authorization"
      == some "Bearer sk-synthetic-beta-2") "different credential authorization"
  ensure (headerValue? (Llm.Request.headers upFinite) "Authorization"
      == some "Bearer sk-synthetic-alpha-1") "first credential authorization unchanged"
  ensure ((Llm.Request.headers upFiniteB).length == 5) "fresh header list length"
  ensure (headerValue? (Llm.Request.headers upFiniteB) "Accept"
      == some "application/json") "fresh header list retains mode accept"
  let upStreamA ← expectOk "stream upstream with credential A"
    (Llm.DeepSeek.buildUpstreamRequest streamPlan credA)
  ensure (headerValue? (Llm.Request.headers upStreamA) "Authorization"
      == some "Bearer sk-synthetic-alpha-1") "stream credential A authorization"
  ensure (headerValue? (Llm.Request.headers upStreamA) "Accept"
      == some "text/event-stream") "stream accept mode"
  ensure ((Llm.Request.headers upFinite).length == 5) "finite header count remains five"

  -- No caller native headers can enter the exchange.
  let callerInput : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := finiteBody.toUTF8
    nativeHeaders := [("X-Caller", "injected")]
  }
  expectCode "caller native headers"
    (Llm.Request.admit RequestLimits.default callerInput) .unsupportedHeader

  -- Direct safe assembly preserves the sealed body, origin and given target/headers.
  let direct ← expectOk "direct assemble"
    (Llm.Request.assembleUpstream finitePlan "/custom/path" (some "a=1")
      [("X-Custom", "value")])
  ensure (Llm.Request.Generic.method direct == "POST") "direct method"
  ensure (Llm.Request.Generic.origin direct == "https://api.deepseek.com:8443") "direct origin"
  ensure (Llm.Request.Generic.path direct == "/custom/path") "direct path"
  ensure (Llm.Request.Generic.query direct == some "a=1") "direct query"
  ensure (Llm.Request.Generic.headers direct == [("X-Custom", "value")]) "direct headers"
  ensure (Llm.Request.Generic.bodyBytes direct == finiteBody.toUTF8) "direct body bytes"
  let directTab ← expectOk "direct tab header value"
    (Llm.Request.assembleUpstream finitePlan "/p" none [("X-Tab", "a\tb")])
  ensure (Llm.Request.Generic.headers directTab == [("X-Tab", "a\tb")]) "tab header value"
  let directSpace ← expectOk "direct space header value"
    (Llm.Request.assembleUpstream finitePlan "/p" none [("X-Space", "a b")])
  ensure (Llm.Request.Generic.headers directSpace == [("X-Space", "a b")]) "space header value"

  -- Invalid credential secrets.
  let nulSecret := "abc" ++ String.ofList [Char.ofNat 0] ++ "def"
  let ctlSecret := "abc" ++ String.ofList [Char.ofNat 7] ++ "def"
  for bad in ["", "has space", "line\nbreak", "carriage\rreturn", "tab\tsecret",
      nulSecret, ctlSecret, "secret-é"] do
    expectCode s!"credential {bad}" (Llm.DeepSeek.Credential.ofSecret bad)
      .invalidCredential
    pure ()

  -- Invalid provider-owned path values.
  for badPath in ["", "chat/completions", "/chat completions", "/chat\r\nX: y",
      "/chat\n", "/chat\r", "/chat?x=1", "/chat#frag"] do
    expectCode s!"path {badPath}"
      (Llm.Request.assembleUpstream finitePlan badPath none []) .invalidParameter (some "path")
    pure ()

  -- Invalid optional queries.
  for badQuery in ["", "a b", "a\r\nb", "a\n", "a\r", "a#b"] do
    expectCode s!"query {badQuery}"
      (Llm.Request.assembleUpstream finitePlan "/p" (some badQuery) [])
      .invalidParameter (some "query")
    pure ()

  -- Invalid header names.
  for badName in ["", "Bad Name", "X\r\nInject", "X:Y", "X\tY", "hé"] do
    expectCode s!"header name {badName}"
      (Llm.Request.assembleUpstream finitePlan "/p" none [(badName, "v")])
      .invalidHeaderValue (some "headerName")
    pure ()

  -- Invalid header values (injection and control characters).
  for badValue in ["v\r\nX-Evil: 1", "v\n", "v\r", nulSecret, ctlSecret, "value-é"] do
    expectCode s!"header value {badValue}"
      (Llm.Request.assembleUpstream finitePlan "/p" none [("X-Test", badValue)])
      .invalidHeaderValue (some "X-Test")
    pure ()

  -- Refusal errors carry no injected header value or credential secret.
  match Llm.Request.assembleUpstream finitePlan "/p" none
      [("X-Test", "v\r\nX-Evil: 1")] with
  | .ok _ => throw <| IO.userError "injection unexpectedly accepted"
  | .error e =>
      let rendered := ErrorResponse.render (ErrorResponse.ofError e)
      ensure (!containsSubstr rendered "X-Evil" && !containsSubstr rendered "\r")
        s!"injection leaked into error response: {rendered}"
      ensure (e.param == some "X-Test") "injection error param"
  match Llm.DeepSeek.Credential.ofSecret "sk-synthetic-secret-leak" with
  | .ok _ => pure ()
  | .error e =>
      let rendered := ErrorResponse.render (ErrorResponse.ofError e)
      ensure (!containsSubstr rendered "sk-synthetic-secret-leak")
        "secret leaked into credential refusal"

  IO.println "upstream_check: PASS"
