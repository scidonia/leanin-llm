/-
  Behavior check for the loopback DeepSeek gateway route (`gateway-check`).

  The executable starts the public `LlmGatewayLeanin.Route.start` route on `127.0.0.1:0`
  against a scripted loopback HTTPS upstream stub (started by `tests/gateway/run.sh` with
  runtime-generated certificates outside the repository), sends raw HTTP/1.1 requests over
  loopback TCP, parses each response structurally, and asserts the route, authentication,
  admission, deployment, forwarding, header-stripping, sanitised-error, credential-count and
  capacity outcomes. Structured observations are printed as `name=value` lines; the process
  exits nonzero on any failed assertion.

  Usage: `gateway-check <stubPort> <caFile> <fixturesDir> <syncDir> [scenario ...]`
-/
import LlmGatewayLeanin
import Llm
import Llm.DeepSeek
import Llm.Deployment
import Llm.Error
import Llm.Json
import LlmClientLeanin
import Http.Wire
import Http.Value
import LeanIn.Net.Tcp
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Io
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import Std.Sync.Mutex

namespace GatewayCheck

open LlmGatewayLeanin

abbrev bearerSecret : String := "synthetic-gateway-caller-bearer"
abbrev providerSecret : String := "sk-synthetic-gateway-provider-key"
abbrev maxBodyBytes : Nat := 512
abbrev maxResponseBytes : Nat := 4096
abbrev exchangeDeadlineMs : Nat := 1500

/-! ## Reporting and assertions -/

structure CheckState where
  port : Nat
  stubPort : Nat
  caFile : String
  fixturesDir : String
  syncDir : String
  lookups : IO.Ref Nat
  storeMode : IO.Ref String
  failures : IO.Ref (Array String)
  hooks : LeanIn.Runtime.Hooks
  clock : LeanIn.Runtime.Clock

def emit (name value : String) : IO Unit := do
  IO.println s!"{name}={value}"
  (← IO.getStdout).flush

private def recordFailure (ctx : CheckState) (label : String) : IO Unit :=
  ctx.failures.modify fun current => current.push label

private def expect (ctx : CheckState) (label : String) (condition : Bool) : IO Unit := do
  if !condition then recordFailure ctx label

private def expectEq (ctx : CheckState) (label : String) (expected actual : String) : IO Unit := do
  if expected != actual then
    recordFailure ctx s!"{label}: expected {reprStr expected} got {reprStr actual}"

private def expectNat (ctx : CheckState) (label : String) (expected actual : Nat) : IO Unit := do
  if expected != actual then
    recordFailure ctx s!"{label}: expected {expected} got {actual}"

/-! ## Files, fixtures and string helpers -/

private def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

private def readFixture (ctx : CheckState) (relative : String) : IO ByteArray := do
  let path := ctx.fixturesDir ++ "/" ++ relative
  if ← System.FilePath.pathExists path then
    IO.FS.readBinFile path
  else
    throw (IO.userError s!"missing fixture file: {path}")

private def readFixtureText (ctx : CheckState) (relative : String) : IO String := do
  let path := ctx.fixturesDir ++ "/" ++ relative
  if ← System.FilePath.pathExists path then
    IO.FS.readFile path
  else
    throw (IO.userError s!"missing fixture file: {path}")

private def setScenario (ctx : CheckState) (scenario : String) : IO Unit :=
  IO.FS.writeFile (ctx.syncDir ++ "/upstream-scenario") (scenario ++ "\n")

private def stubText (ctx : CheckState) : IO String := do
  let path := ctx.syncDir ++ "/stub.out"
  if ← System.FilePath.pathExists path then
    try
      IO.FS.readFile path
    catch _ =>
      pure ""
  else
    pure ""

private def lineValue? (text key : String) : Option String :=
  (text.splitOn "\n").findSome? fun line =>
    if line.startsWith (key ++ "=") then
      some (String.ofList (line.toList.drop (key.length + 1)))
    else none

private def trimText (s : String) : String :=
  let chars := s.toList
  let rec dropLeft : List Char → List Char
    | c :: rest => if c == ' ' || c == '\t' || c == '\r' || c == '\n' then dropLeft rest else c :: rest
    | [] => []
  let rec dropRight : List Char → List Char
    | [] => []
    | c :: rest =>
        let rest' := dropRight rest
        if rest'.isEmpty && (c == ' ' || c == '\t' || c == '\r' || c == '\n') then [] else c :: rest'
  String.ofList (dropRight (dropLeft chars))

private def stubRequestCount (ctx : CheckState) : IO Nat := do
  let text ← stubText ctx
  pure (((lineValue? text "request_count").bind String.toNat?).getD 0)

private def stubField (ctx : CheckState) (number : Nat) (field : String) : IO String := do
  let text ← stubText ctx
  pure ((lineValue? text s!"request_{number}_{field}").getD "missing")

private def requestBody (ctx : CheckState) (number : Nat) : IO (Option ByteArray) := do
  let path := ctx.syncDir ++ "/request-" ++ toString number ++ ".body"
  if ← System.FilePath.pathExists path then
    pure (some (← IO.FS.readBinFile path))
  else
    pure none

private def waitForRequestCount (ctx : CheckState) (target : Nat) : Nat → IO Bool
  | 0 => do
      pure ((← stubRequestCount ctx) >= target)
  | n + 1 => do
      if (← stubRequestCount ctx) >= target then
        pure true
      else do
        IO.sleep 5
        waitForRequestCount ctx target n

/-! ## Raw loopback HTTP/1.1 client -/

structure ParsedResponse where
  status : Nat := 0
  headers : List (String × String) := []
  body : ByteArray := ByteArray.empty
  rawSize : Nat := 0
deriving Repr

private def parseResponse (bytes : ByteArray) : ParsedResponse :=
  match Http.Wire.findHeadEnd bytes with
  | none => { rawSize := bytes.size }
  | some headEnd =>
      let headBytes := bytes.extract 0 headEnd
      match String.fromUTF8? headBytes with
      | none => { rawSize := bytes.size }
      | some headText =>
          let lines := headText.splitOn "\r\n"
          match lines with
          | statusLine :: fieldLines =>
              let status :=
                match statusLine.splitOn " " with
                | _ :: codeText :: _ => codeText.toNat?.getD 0
                | _ => 0
              let headers := fieldLines.filterMap fun line =>
                if line.isEmpty then none
                else
                  match line.splitOn ":" with
                  | name :: rest =>
                      some (trimText name, trimText (String.intercalate ":" rest))
                  | [] => none
              let bodyRaw := bytes.extract (headEnd + 4) bytes.size
              let contentLength? := headers.findSome? fun (name, value) =>
                if name.toLower == "content-length" then (trimText value).toNat? else none
              let body :=
                match contentLength? with
                | some n => bodyRaw.extract 0 (min n bodyRaw.size)
                | none => bodyRaw
              { status := status, headers := headers, body := body, rawSize := bytes.size }
          | [] => { rawSize := bytes.size }

private def headerValues (response : ParsedResponse) (name : String) : List String :=
  response.headers.filterMap fun (n, v) =>
    if n.toLower == name.toLower then some v else none

private def headerValue? (response : ParsedResponse) (name : String) : Option String :=
  match headerValues response name with
  | [value] => some value
  | _ => none

private def headerNamesLower (response : ParsedResponse) : List String :=
  response.headers.map fun (n, _) => n.toLower

private def forbiddenHeaderNames : List String :=
  ["set-cookie", "location", "www-authenticate", "x-powered-by", "x-upstream-route",
   "transfer-encoding", "content-encoding"]

private def hasForbiddenHeader (headers : List (String × String)) : Bool :=
  headers.any fun (name, _) => forbiddenHeaderNames.contains name.toLower

private def netErrorText : LeanIn.Net.Error → String
  | .connect message => s!"connect: {message}"
  | .dns message => s!"dns: {message}"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io message => s!"io: {message}"

private def liftNet {α : Type} (action : LeanIn.Task.EAsync LeanIn.Net.Error α) :
    LeanIn.Task.EAsync IO.Error α :=
  ⟨fun k ctx => action.step (fun result ctx' =>
    k (match result with
      | .ok value => .ok value
      | .error error => .error (.userError (netErrorText error))) ctx') ctx⟩

private partial def readToEnd (client : LeanIn.Net.Tcp.Client) :
    LeanIn.Task.EAsync IO.Error ByteArray := do
  let mut wire := ByteArray.empty
  let mut reading := true
  while reading do
    match ← LeanIn.Net.Tcp.recv client 65536 with
    | none => reading := false
    | some bytes => wire := wire ++ bytes
  pure wire

private def exchangeRequest (port : Nat) (request : ByteArray) :
    LeanIn.Task.EAsync IO.Error ByteArray := do
  let client ← liftNet
    (LeanIn.Net.Tcp.connectAddr (LeanIn.Runtime.loopback port.toUInt16))
  LeanIn.Net.Tcp.send client request
  readToEnd client

private def tcpExchangeRaw (port : Nat) (request : ByteArray) :
    IO (Except String ByteArray) := do
  let clientExecutor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome ← try
      LeanIn.Runtime.withCarrierLoop fun loop => do
        let result : Except IO.Error ByteArray ← try
            LeanIn.Runtime.runOn loop clientExecutor (exchangeRequest port request)
          catch error => pure (.error error)
        try clientExecutor.stop catch _ => pure ()
        pure result
    catch error =>
      try clientExecutor.stop catch _ => pure ()
      pure (.error error)
  match outcome with
  | .ok bytes => pure (.ok bytes)
  | .error error => pure (.error (toString error))

private def sendRaw (ctx : CheckState) (request : ByteArray) : IO ParsedResponse := do
  match ← tcpExchangeRaw ctx.port request with
  | .ok bytes => pure (parseResponse bytes)
  | .error detail => do
      recordFailure ctx s!"request_transport_error: {detail}"
      pure {}

private def buildRequest (method target version : String)
    (headers : List (String × String)) (body : ByteArray) : ByteArray :=
  let headLines :=
    (method ++ " " ++ target ++ " " ++ version) ::
      (headers.map fun (name, value) => name ++ ": " ++ value)
  let headText := String.intercalate "\r\n" headLines ++ "\r\n\r\n"
  headText.toUTF8 ++ body

private def defaultHeaders (ctx : CheckState) (body : ByteArray) :
    List (String × String) := [
  ("Host", s!"127.0.0.1:{ctx.port}"),
  ("Content-Type", "application/json"),
  ("Authorization", "Bearer " ++ bearerSecret),
  ("Content-Length", toString body.size),
  ("Connection", "close")
]

private def removeHeader (headers : List (String × String)) (name : String) :
    List (String × String) :=
  headers.filter fun (n, _) => n.toLower != name.toLower

private def replaceHeader (headers : List (String × String)) (name value : String) :
    List (String × String) :=
  removeHeader headers name ++ [(name, value)]

private def rawRequest (_ctx : CheckState) (body : ByteArray)
    (headers : List (String × String)) : ByteArray :=
  buildRequest "POST" chatCompletionsPath "HTTP/1.1" headers body

/-! ## Envelope and response assertions -/

private def errorField (fields : List (String × Llm.Json.JsonNode)) (key : String) :
    Option Llm.Json.JsonNode :=
  (fields.find? fun (k, _) => k == key).map Prod.snd

private structure ErrorEnvelope where
  message : String
  type : String
  code : String
  param : Option String
deriving Repr

private def parseErrorEnvelope (body : ByteArray) : Option ErrorEnvelope :=
  match Llm.Json.parseStrictJson {} body with
  | .error _ => none
  | .ok (.object members) =>
      match members.find? (fun (k, _) => k == "error") with
      | some (_, .object fields) =>
          let message? := match errorField fields "message" with
            | some (.string value) => some value
            | _ => none
          let type? := match errorField fields "type" with
            | some (.string value) => some value
            | _ => none
          let code? := match errorField fields "code" with
            | some (.string value) => some value
            | _ => none
          let param? := match errorField fields "param" with
            | some .null => some (none : Option String)
            | some (.string value) => some (some value)
            | _ => none
          match message?, type?, code?, param? with
          | some message, some type, some code, some param =>
              some { message := message, type := type, code := code, param := param }
          | _, _, _, _ => none
      | _ => none
  | _ => none

private def assertError (ctx : CheckState) (label : String) (response : ParsedResponse)
    (status : Nat) (code : String) (errorType : String) (param : Option String) : IO Unit := do
  expectNat ctx (label ++ ".status") status response.status
  expectNat ctx (label ++ ".error_content_type_count") 1
    (headerValues response "content-type").length
  expectEq ctx (label ++ ".error_content_type") "application/json"
    ((headerValue? response "content-type").getD "")
  expectNat ctx (label ++ ".error_content_length_count") 1
    (headerValues response "content-length").length
  expectEq ctx (label ++ ".error_content_length") (toString response.body.size)
    ((headerValue? response "content-length").getD "")
  match parseErrorEnvelope response.body with
  | none =>
      recordFailure ctx
        s!"{label}.envelope: expected provider-shaped error envelope, got {reprStr (String.fromUTF8? response.body)}"
  | some envelope =>
      expectEq ctx (label ++ ".code") code envelope.code
      expectEq ctx (label ++ ".type") errorType envelope.type
      expect ctx (label ++ ".message_nonempty") (!envelope.message.isEmpty)
      match param, envelope.param with
      | none, none => pure ()
      | some expected, some actual => expectEq ctx (label ++ ".param") expected actual
      | _, _ =>
          recordFailure ctx
            s!"{label}.param: expected {reprStr param} got {reprStr envelope.param}"
  let bodyText := (String.fromUTF8? response.body).getD ""
  expect ctx (label ++ ".caller_bearer_absent")
    (!containsSubstr bodyText bearerSecret)
  expect ctx (label ++ ".caller_bearer_detector_control")
    (containsSubstr ("Authorization: Bearer " ++ bearerSecret) bearerSecret)
  expect ctx (label ++ ".provider_secret_absent")
    (!containsSubstr bodyText providerSecret)
  expect ctx (label ++ ".provider_secret_detector_control")
    (containsSubstr ("Authorization: Bearer " ++ providerSecret) providerSecret)

private def assertSuccess (ctx : CheckState) (label : String) (response : ParsedResponse)
    (expectedBody : ByteArray) (expectedContentType : String := "application/json") : IO Unit := do
  expectNat ctx (label ++ ".status") 200 response.status
  expect ctx (label ++ ".body_identical") (response.body == expectedBody)
  expectNat ctx (label ++ ".content_type_count") 1
    (headerValues response "content-type").length
  match headerValue? response "content-type" with
  | some value => expectEq ctx (label ++ ".content_type") expectedContentType value
  | none => recordFailure ctx (label ++ ".content_type_absent")
  expectNat ctx (label ++ ".content_length_count") 1
    (headerValues response "content-length").length
  match headerValue? response "content-length" with
  | some value =>
      expectEq ctx (label ++ ".content_length") (toString expectedBody.size) value
  | none => recordFailure ctx (label ++ ".content_length_absent")
  let names := headerNamesLower response
  let allowed := ["content-type", "content-length", "connection", "x-request-id"]
  let unexpected := names.filter fun name => !allowed.contains name
  expect ctx (label ++ ".only_allowlisted_headers") unexpected.isEmpty
  expect ctx (label ++ ".no_forbidden_headers")
    (!hasForbiddenHeader response.headers)
  for forbidden in forbiddenHeaderNames do
    expect ctx (label ++ "." ++ forbidden ++ "_absent") !names.contains forbidden
  let bodyText := (String.fromUTF8? response.body).getD ""
  expect ctx (label ++ ".provider_secret_absent")
    (!containsSubstr bodyText providerSecret)
  expect ctx (label ++ ".provider_secret_detector_control")
    (containsSubstr ("Authorization: Bearer " ++ providerSecret) providerSecret)
  expect ctx (label ++ ".caller_bearer_absent")
    (!containsSubstr bodyText bearerSecret)
  expect ctx (label ++ ".caller_bearer_detector_control")
    (containsSubstr ("Authorization: Bearer " ++ bearerSecret) bearerSecret)

private def snapshot (ctx : CheckState) : IO (Nat × Nat) := do
  pure (← ctx.lookups.get, ← stubRequestCount ctx)

private def expectNoProvider (ctx : CheckState) (label : String) (before : Nat × Nat) :
    IO Unit := do
  expectNat ctx (label ++ ".credential_lookup_count")
    before.1 (← ctx.lookups.get)
  expectNat ctx (label ++ ".upstream_request_count")
    before.2 (← stubRequestCount ctx)

private def expectDispatched (ctx : CheckState) (label : String) (before : Nat × Nat) :
    IO Unit := do
  expectNat ctx (label ++ ".credential_lookup_count")
    (before.1 + 1) (← ctx.lookups.get)
  expectNat ctx (label ++ ".upstream_request_count")
    (before.2 + 1) (← stubRequestCount ctx)

private def checkUpstreamRequest (ctx : CheckState) (label : String) (number : Nat)
    (fixtureBytes : ByteArray) : IO Unit := do
  expectEq ctx (label ++ ".upstream_method") "POST" (← stubField ctx number "method")
  expectEq ctx (label ++ ".upstream_path") "/chat/completions"
    (← stubField ctx number "path")
  expectEq ctx (label ++ ".upstream_host") s!"127.0.0.1:{ctx.stubPort}"
    (← stubField ctx number "host")
  expectEq ctx (label ++ ".upstream_authorization")
    ("Bearer " ++ providerSecret) (← stubField ctx number "authorization")
  expectEq ctx (label ++ ".upstream_authorization_count") "1"
    (← stubField ctx number "authorization_count")
  expectEq ctx (label ++ ".upstream_content_type") "application/json"
    (← stubField ctx number "content_type")
  expectEq ctx (label ++ ".upstream_accept") "application/json"
    (← stubField ctx number "accept")
  expectEq ctx (label ++ ".upstream_content_length") (toString fixtureBytes.size)
    (← stubField ctx number "content_length")
  expectEq ctx (label ++ ".upstream_header_count") "5"
    (← stubField ctx number "header_count")
  let headerNames ← stubField ctx number "header_names"
  for name in ["Host", "Authorization", "Content-Type", "Content-Length", "Accept"] do
    expect ctx (label ++ ".upstream_header_" ++ name)
      ((headerNames.splitOn ",").contains name)
  let authorization ← stubField ctx number "authorization"
  expect ctx (label ++ ".caller_bearer_not_upstream")
    (!containsSubstr authorization bearerSecret)
  expect ctx (label ++ ".caller_bearer_upstream_detector_control")
    (containsSubstr ("Authorization: Bearer " ++ bearerSecret) bearerSecret)
  match ← requestBody ctx number with
  | some bodyBytes =>
      expect ctx (label ++ ".upstream_body_identical") (bodyBytes == fixtureBytes)
  | none =>
      recordFailure ctx (label ++ ".upstream_body_missing")

/-! ## Configuration and credential store -/

private def makeCredentialStore (lookups : IO.Ref Nat) (storeMode : IO.Ref String) :
    Llm.Deployment.CredentialRef →
      IO (Except LlmClientLeanin.CredentialError Llm.DeepSeek.Credential) :=
  fun _ => do
    lookups.modify fun n => n + 1
    let mode ← storeMode.get
    match mode with
    | "missing" => pure (.error .missing)
    | "refused" => pure (.error .refused)
    | "throw" => throw (IO.userError "synthetic credential store failure")
    | _ =>
        match Llm.DeepSeek.Credential.ofSecret providerSecret with
        | .ok credential => pure (.ok credential)
        | .error _ => pure (.error .refused)

private def mkDeployment (id model origin : String) (upstreamModel : Option String := none) :
    Except Llm.Error.Error Llm.Deployment.Deployment := do
  let idV ← Llm.Deployment.DeploymentId.ofString id
  let originV ← Llm.Deployment.Origin.ofString origin
  let crefV ← Llm.Deployment.CredentialRef.ofString "synthetic-gateway"
  pure {
    id := idV
    provider := Llm.Deployment.ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := model
    upstreamModel := upstreamModel
    origin := originV
    apiVersion := some "v-syn-2026-01"
    credentialRef := crefV
    usageRole := .owner
  }

private def buildDeployments (stubPort : Nat) :
    Except Llm.Error.Error (List Llm.Deployment.Deployment) := do
  let chat ← mkDeployment "deepseek-chat-main" "deepseek-chat"
    s!"https://127.0.0.1:{stubPort}"
  let reasoner ← mkDeployment "deepseek-reasoner-main" "deepseek-reasoner"
    s!"https://127.0.0.1:{stubPort}"
  let rewrite ← mkDeployment "deepseek-rewrite-main" "deepseek-rewrite"
    s!"https://127.0.0.1:{stubPort}" (some "deepseek-other")
  let closed ← mkDeployment "deepseek-closed-main" "deepseek-closed"
    "https://127.0.0.1:1"
  pure [chat, reasoner, rewrite, closed]

/-! ## Scenario helpers -/

private def bodyFixture (ctx : CheckState) (name : String) : IO ByteArray :=
  if name.startsWith "responses/" then
    readFixture ctx name
  else
    readFixture ctx ("requests/" ++ name)

private def sendValid (ctx : CheckState) (body : ByteArray) : IO ParsedResponse := do
  sendRaw ctx (rawRequest ctx body (defaultHeaders ctx body))

private def expectRefusal (ctx : CheckState) (label : String) (scenario : String)
    (request : ByteArray) (status : Nat) (code : String) (errorType : String)
    (param : Option String) : IO Unit := do
  setScenario ctx scenario
  let before ← snapshot ctx
  let response ← sendRaw ctx request
  assertError ctx label response status code errorType param
  expectNoProvider ctx label before

/-! ## Scenarios -/

private def scenarioRouteMethod (ctx : CheckState) : IO Unit := do
  let body ← bodyFixture ctx "success_chat.json"
  let headers := defaultHeaders ctx body
  let request := buildRequest "GET" chatCompletionsPath "HTTP/1.1" headers body
  expectRefusal ctx "route-method" "success" request 405 "method_not_allowed"
    "invalid_request_error" none

private def scenarioRouteTarget (ctx : CheckState) : IO Unit := do
  let body ← bodyFixture ctx "success_chat.json"
  let headers := defaultHeaders ctx body
  let queryRequest := buildRequest "POST"
    "/deepseek/v1/chat/completions?api-version=1" "HTTP/1.1" headers body
  expectRefusal ctx "route-target.query" "success" queryRequest 404 "route_not_found"
    "invalid_request_error" none
  let trailingRequest := buildRequest "POST"
    "/deepseek/v1/chat/completions/" "HTTP/1.1" headers body
  expectRefusal ctx "route-target.trailing" "success" trailingRequest 404 "route_not_found"
    "invalid_request_error" none
  let wrongPrefixRequest := buildRequest "POST"
    "/v1/chat/completions" "HTTP/1.1" headers body
  expectRefusal ctx "route-target.wrong_prefix" "success" wrongPrefixRequest 404
    "route_not_found" "invalid_request_error" none
  let wrongPathRequest := buildRequest "POST"
    "/deepseek/v1/other" "HTTP/1.1" headers body
  expectRefusal ctx "route-target.other_path" "success" wrongPathRequest 404
    "route_not_found" "invalid_request_error" none

private def scenarioRouteVersion (ctx : CheckState) : IO Unit := do
  let body ← bodyFixture ctx "success_chat.json"
  let headers := defaultHeaders ctx body
  let request := buildRequest "POST" chatCompletionsPath "HTTP/1.0" headers body
  expectRefusal ctx "route-version" "success" request 400 "invalid_request"
    "invalid_request_error" (some "version")

private def scenarioRouteHeaders (ctx : CheckState) : IO Unit := do
  let body ← bodyFixture ctx "success_chat.json"
  let base := defaultHeaders ctx body
  let unknownRequest :=
    rawRequest ctx body (base ++ [("X-Forwarded-For", "127.0.0.1")])
  expectRefusal ctx "route-headers.unknown" "success" unknownRequest 400
    "unsupported_header" "invalid_request_error" (some "x-forwarded-for")
  let duplicateTypeRequest :=
    rawRequest ctx body (base ++ [("Content-Type", "application/json")])
  expectRefusal ctx "route-headers.duplicate_content_type" "success"
    duplicateTypeRequest 400 "unsupported_header" "invalid_request_error"
    (some "content-type")
  let duplicateHostRequest :=
    rawRequest ctx body (base ++ [("Host", s!"127.0.0.1:{ctx.port}")])
  expectRefusal ctx "route-headers.duplicate_host" "success" duplicateHostRequest 400
    "unsupported_header" "invalid_request_error" (some "host")
  let encodedRequest :=
    rawRequest ctx body (replaceHeader base "Content-Encoding" "gzip")
  expectRefusal ctx "route-headers.content_encoding" "success" encodedRequest 400
    "unsupported_header" "invalid_request_error" (some "content-encoding")
  let missingTypeRequest := rawRequest ctx body (removeHeader base "Content-Type")
  expectRefusal ctx "route-headers.missing_content_type" "success" missingTypeRequest 415
    "unsupported_media_type" "invalid_request_error" none
  let wrongTypeRequest :=
    rawRequest ctx body (replaceHeader base "Content-Type" "text/plain")
  expectRefusal ctx "route-headers.wrong_content_type" "success" wrongTypeRequest 415
    "unsupported_media_type" "invalid_request_error" none

private def scenarioAuth (ctx : CheckState) : IO Unit := do
  let body ← bodyFixture ctx "success_chat.json"
  let base := defaultHeaders ctx body
  let missingRequest := rawRequest ctx body (removeHeader base "Authorization")
  expectRefusal ctx "auth-missing" "success" missingRequest 401 "unauthorized"
    "authentication_error" none
  let malformedBody ← bodyFixture ctx "invalid_json.json"
  let malformedHeaders := defaultHeaders ctx malformedBody
  let missingInvalidBodyRequest := rawRequest ctx malformedBody
    (removeHeader malformedHeaders "Authorization")
  expectRefusal ctx "auth-missing.before_body" "success" missingInvalidBodyRequest 401
    "unauthorized" "authentication_error" none
  let duplicateRequest :=
    rawRequest ctx body (base ++ [("Authorization", "Bearer wrong-synthetic-token")])
  expectRefusal ctx "auth-duplicate" "success" duplicateRequest 401 "unauthorized"
    "authentication_error" none
  let malformedRequest :=
    rawRequest ctx body (replaceHeader base "Authorization" "Basic synthetic")
  expectRefusal ctx "auth-malformed" "success" malformedRequest 401 "unauthorized"
    "authentication_error" none
  let wrongRequest :=
    rawRequest ctx body (replaceHeader base "Authorization" "Bearer wrong-synthetic-token")
  expectRefusal ctx "auth-wrong" "success" wrongRequest 401 "unauthorized"
    "authentication_error" none

private def scenarioAuthAccepted (ctx : CheckState) : IO Unit := do
  setScenario ctx "success"
  let body ← bodyFixture ctx "success_chat.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  let before ← snapshot ctx
  let response ← sendValid ctx body
  assertSuccess ctx "auth-accepted" response successBody
  expectDispatched ctx "auth-accepted" before
  checkUpstreamRequest ctx "auth-accepted" (before.2 + 1) body

private def scenarioAdmission (ctx : CheckState) : IO Unit := do
  let check (label fixture : String) (status : Nat) (code : String)
      (param : Option String := none) : IO Unit := do
    let body ← bodyFixture ctx fixture
    let request := rawRequest ctx body (defaultHeaders ctx body)
    expectRefusal ctx label "success" request status code "invalid_request_error" param
  check "admission-invalid-json" "invalid_json.json" 400 "invalid_json"
  check "admission-non-object" "non_object_root.json" 400 "invalid_body"
  check "admission-duplicate-key" "duplicate_nested_key.json" 400 "duplicate_json_key"
  check "admission-escaped-duplicate" "escaped_duplicate_key.json" 400 "duplicate_json_key"
  check "admission-routing-override" "routing_override.json" 400
    "routing_override_forbidden" (some "base_url")
  check "admission-privileged-mode" "privileged_mode.json" 400 "unsupported_mode"
    (some "web_search")
  check "admission-stream-mode" "stream_true.json" 400 "unsupported_mode" (some "stream")
  let emptyRequest := rawRequest ctx ByteArray.empty
    (defaultHeaders ctx ByteArray.empty)
  expectRefusal ctx "admission-empty-body" "success" emptyRequest 400 "empty_body"
    "invalid_request_error" none

private def limitBody (size : Nat) : ByteArray :=
  let base :=
    "{\"model\":\"deepseek-chat\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"limit\"}]}".toUTF8
  if size <= base.size then
    base.extract 0 size
  else
    let padding := ByteArray.mk ((List.replicate (size - base.size) (32 : UInt8)).toArray)
    base ++ padding

private def scenarioBodyLimitExact (ctx : CheckState) : IO Unit := do
  setScenario ctx "success"
  let body := limitBody maxBodyBytes
  let successBody ← bodyFixture ctx "responses/success.json"
  let before ← snapshot ctx
  let response ← sendValid ctx body
  assertSuccess ctx "body-limit-exact" response successBody
  expectDispatched ctx "body-limit-exact" before
  checkUpstreamRequest ctx "body-limit-exact" (before.2 + 1) body

private def scenarioBodyLimitTooLarge (ctx : CheckState) : IO Unit := do
  setScenario ctx "success"
  let body := limitBody (maxBodyBytes + 1)
  let request := rawRequest ctx body (defaultHeaders ctx body)
  let before ← snapshot ctx
  let response ← sendRaw ctx request
  expectNat ctx "body-limit-too-large.status" 413 response.status
  expectNoProvider ctx "body-limit-too-large" before

private def hexDigit (n : Nat) : Char :=
  if n < 10 then Char.ofNat ('0'.toNat + n)
  else Char.ofNat ('a'.toNat + (n - 10))

private partial def natToHexAux (n : Nat) (acc : List Char) : String :=
  if n == 0 then String.ofList acc
  else natToHexAux (n / 16) (hexDigit (n % 16) :: acc)

private def natToHex (n : Nat) : String :=
  if n == 0 then "0" else natToHexAux n []

private def chunkedBody (payload : ByteArray) : ByteArray :=
  let sizeText := natToHex payload.size
  (sizeText ++ "\r\n").toUTF8 ++ payload ++ "\r\n".toUTF8 ++ "0\r\n\r\n".toUTF8

private def scenarioBodyLimitStreamed (ctx : CheckState) : IO Unit := do
  setScenario ctx "success"
  let payload := limitBody (maxBodyBytes + 1)
  let headers := removeHeader (defaultHeaders ctx ByteArray.empty) "Content-Length"
  let headers := replaceHeader headers "Transfer-Encoding" "chunked"
  let headLines := ("POST " ++ chatCompletionsPath ++ " HTTP/1.1") ::
    (headers.map fun (n, v) => n ++ ": " ++ v)
  let request := (String.intercalate "\r\n" headLines ++ "\r\n\r\n").toUTF8
    ++ chunkedBody payload
  let before ← snapshot ctx
  let response ← sendRaw ctx request
  expect ctx "body-limit-streamed.closed_without_status" (response.status == 0)
  expectNoProvider ctx "body-limit-streamed" before

private def scenarioBodyTrailers (ctx : CheckState) : IO Unit := do
  setScenario ctx "success"
  let payload ← bodyFixture ctx "success_chat.json"
  let headers := removeHeader (defaultHeaders ctx payload) "Content-Length"
  let headers := replaceHeader headers "Transfer-Encoding" "chunked"
  let headLines := ("POST " ++ chatCompletionsPath ++ " HTTP/1.1") ::
    (headers.map fun (n, v) => n ++ ": " ++ v)
  let body := (natToHex payload.size ++ "\r\n").toUTF8 ++ payload ++ "\r\n".toUTF8
    ++ "0\r\nX-Synthetic-Trailer: inert\r\n\r\n".toUTF8
  let request := (String.intercalate "\r\n" headLines ++ "\r\n\r\n").toUTF8 ++ body
  let before ← snapshot ctx
  let response ← sendRaw ctx request
  assertError ctx "body-trailers" response 400 "invalid_request" "invalid_request_error"
    (some "trailer")
  expectNoProvider ctx "body-trailers" before

private def scenarioContentTypeCharset (ctx : CheckState) : IO Unit := do
  setScenario ctx "success"
  let body ← bodyFixture ctx "success_chat.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  let headers := replaceHeader (defaultHeaders ctx body) "Content-Type"
    "application/json; charset=utf-8"
  let before ← snapshot ctx
  let response ← sendRaw ctx (rawRequest ctx body headers)
  assertSuccess ctx "media-type-charset" response successBody
  expectDispatched ctx "media-type-charset" before
  checkUpstreamRequest ctx "media-type-charset" (before.2 + 1) body

private def scenarioAcceptedFixture (ctx : CheckState) (label fixture : String) : IO Unit := do
  setScenario ctx "success"
  let body ← bodyFixture ctx fixture
  let successBody ← bodyFixture ctx "responses/success.json"
  let before ← snapshot ctx
  let response ← sendValid ctx body
  assertSuccess ctx label response successBody
  expectDispatched ctx label before
  checkUpstreamRequest ctx label (before.2 + 1) body

private def scenarioDeployment (ctx : CheckState) : IO Unit := do
  setScenario ctx "success"
  let reasonerBody ← bodyFixture ctx "success_reasoner.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  let before ← snapshot ctx
  let response ← sendValid ctx reasonerBody
  assertSuccess ctx "deployment-reasoner" response successBody
  expectDispatched ctx "deployment-reasoner" before
  checkUpstreamRequest ctx "deployment-reasoner" (before.2 + 1) reasonerBody
  let unknownBody :=
    "{\"model\":\"deepseek-unknown\",\"messages\":[{\"role\":\"user\",\"content\":\"unknown\"}]}".toUTF8
  expectRefusal ctx "deployment-unknown" "success"
    (rawRequest ctx unknownBody (defaultHeaders ctx unknownBody)) 404
    "deployment_not_found" "invalid_request_error" none
  let rewriteBody :=
    "{\"model\":\"deepseek-rewrite\",\"messages\":[{\"role\":\"user\",\"content\":\"rewrite\"}]}".toUTF8
  expectRefusal ctx "deployment-rewrite" "success"
    (rawRequest ctx rewriteBody (defaultHeaders ctx rewriteBody)) 400
    "model_rewrite_unsupported" "invalid_request_error" none

private def scenarioDeploymentDuplicate (ctx : CheckState) : IO Unit := do
  match StaticBearer.ofString bearerSecret with
  | .error _ => recordFailure ctx "deployment-duplicate-key.bearer"
  | .ok bearer =>
      match buildDeployments ctx.stubPort with
      | .error error => recordFailure ctx s!"deployment-duplicate-key.build: {reprStr error}"
      | .ok deployments =>
          let before ← snapshot ctx
          match deployments with
          | first :: _ =>
              let duplicateList := deployments ++ [first]
              match GatewayConfig.create duplicateList bearer
                  (makeCredentialStore ctx.lookups ctx.storeMode) ctx.hooks ctx.clock with
              | .ok _ => recordFailure ctx "deployment-duplicate-key.accepted"
              | .error error =>
                  match error with
                  | .core coreError =>
                      expect ctx "deployment-duplicate-key.code"
                        (coreError.code == .duplicateDeployment)
                  | _ =>
                      recordFailure ctx
                        s!"deployment-duplicate-key.wrong_error: {reprStr error}"
          | [] => recordFailure ctx "deployment-duplicate-key.empty_deployments"
          expectNoProvider ctx "deployment-duplicate-key" before

private def scenarioForwarding (ctx : CheckState) : IO Unit := do
  setScenario ctx "success"
  let body ← bodyFixture ctx "success_chat.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  let before ← snapshot ctx
  let response ← sendValid ctx body
  assertSuccess ctx "forwarding" response successBody
  expectDispatched ctx "forwarding" before
  checkUpstreamRequest ctx "forwarding" (before.2 + 1) body
  let bodyText := (String.fromUTF8? successBody).getD ""
  expect ctx "forwarding.provider_marker_detector_control"
    (containsSubstr bodyText "Synthetic gateway answer.")
  -- The header-stripping detector fires on a positive control head carrying each forbidden field.
  let forbiddenNames := forbiddenHeaderNames
  let controlHead : List (String × String) :=
    (forbiddenNames.map fun name => (name, "synthetic")) ++ [("Content-Type", "application/json")]
  let forbiddenDetector (headers : List (String × String)) : Bool :=
    hasForbiddenHeader headers
  expect ctx "forwarding.forbidden_header_detector_control" (forbiddenDetector controlHead)
  expect ctx "forwarding.forbidden_header_detector_control_each"
    (forbiddenNames.all fun name => forbiddenDetector [(name, "synthetic")])
  expect ctx "forwarding.allowed_header_detector_negative_control"
    (!forbiddenDetector [("Content-Type", "application/json")])

private def scenarioResponseNoContentType (ctx : CheckState) : IO Unit := do
  setScenario ctx "no-content-type"
  let body ← bodyFixture ctx "success_chat.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  let before ← snapshot ctx
  let response ← sendValid ctx body
  assertSuccess ctx "response-no-content-type" response successBody "application/json"
  expectDispatched ctx "response-no-content-type" before
  checkUpstreamRequest ctx "response-no-content-type" (before.2 + 1) body

private def expectHeaderAbsent (ctx : CheckState) (label : String) (response : ParsedResponse)
    (name : String) : IO Unit := do
  expectNat ctx (label ++ "." ++ name.toLower ++ "_absent_count") 0
    (headerValues response name).length

private def expectHeader (ctx : CheckState) (label : String) (response : ParsedResponse)
    (name expected : String) : IO Unit := do
  match headerValue? response name with
  | some value => expectEq ctx (label ++ ".header_" ++ name.toLower) expected value
  | none => recordFailure ctx (label ++ ".header_" ++ name.toLower ++ "_absent")

private def expectHeaderPresenceDetectorControls (ctx : CheckState) (label : String) :
    IO Unit := do
  let control : ParsedResponse := {
    status := 200
    headers := [
      ("X-Request-Id", "synthetic-request-id-control"),
      ("Retry-After", "120")
    ]
  }
  expect ctx (label ++ ".x_request_id_detector_control")
    (headerValues control "X-Request-Id" == ["synthetic-request-id-control"] &&
      headerValue? control "X-Request-Id" == some "synthetic-request-id-control")
  expect ctx (label ++ ".retry_after_detector_control")
    (headerValues control "Retry-After" == ["120"] &&
      headerValue? control "Retry-After" == some "120")

private def scenarioUpstreamError (ctx : CheckState) (label scenario : String)
    (expectedStatus : Nat) (expectedCode : String) (expectedType : String) : IO Unit := do
  setScenario ctx scenario
  let body ← bodyFixture ctx "success_chat.json"
  let before ← snapshot ctx
  let response ← sendValid ctx body
  assertError ctx label response expectedStatus expectedCode expectedType none
  expectDispatched ctx label before
  let responseText := (String.fromUTF8? response.body).getD ""
  let providerErrorText ← readFixtureText ctx "responses/provider_error.json"
  expect ctx (label ++ ".provider_marker_detector_control")
    (containsSubstr providerErrorText "provider-secret-marker")
  expect ctx (label ++ ".provider_marker_absent")
    (!containsSubstr responseText "provider-secret-marker")
  expect ctx (label ++ ".provider_url_absent")
    (!containsSubstr responseText "provider.invalid")
  expect ctx (label ++ ".provider_account_absent")
    (!containsSubstr responseText "account-9876")
  expectHeaderPresenceDetectorControls ctx label
  expectHeaderAbsent ctx label response "Retry-After"
  expectHeaderAbsent ctx label response "X-Request-Id"

private def scenarioUpstreamHeaderPreserved (ctx : CheckState) (label scenario : String)
    (expectedStatus : Nat) (expectedCode expectedType : String)
    (expectedRequestId? expectedRetry? : Option String) : IO Unit := do
  setScenario ctx scenario
  let body ← bodyFixture ctx "success_chat.json"
  let before ← snapshot ctx
  let response ← sendValid ctx body
  assertError ctx label response expectedStatus expectedCode expectedType none
  expectDispatched ctx label before
  expectHeader ctx label response "Content-Type" "application/json"
  match expectedRequestId? with
  | some value => expectHeader ctx label response "X-Request-Id" value
  | none => expectHeaderAbsent ctx label response "X-Request-Id"
  match expectedRetry? with
  | some value => expectHeader ctx label response "Retry-After" value
  | none => expectHeaderAbsent ctx label response "Retry-After"
  let responseText := (String.fromUTF8? response.body).getD ""
  let providerErrorText ← readFixtureText ctx "responses/provider_error.json"
  expect ctx (label ++ ".provider_marker_detector_control")
    (containsSubstr providerErrorText "provider-secret-marker")
  expect ctx (label ++ ".provider_marker_absent")
    (!containsSubstr responseText "provider-secret-marker")
  expect ctx (label ++ ".provider_url_absent")
    (!containsSubstr responseText "provider.invalid")
  expect ctx (label ++ ".provider_account_absent")
    (!containsSubstr responseText "account-9876")

private def scenarioForwardingHeaderScenario (ctx : CheckState) (label scenario : String)
    (expectedRequestId? : Option String) : IO Unit := do
  setScenario ctx scenario
  let body ← bodyFixture ctx "success_chat.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  let before ← snapshot ctx
  let response ← sendValid ctx body
  assertSuccess ctx label response successBody
  expectDispatched ctx label before
  checkUpstreamRequest ctx label (before.2 + 1) body
  let forbiddenControlHeaders : List (String × String) :=
    forbiddenHeaderNames.map fun name => (name, "synthetic")
  expect ctx (label ++ ".forbidden_header_detector_control")
    (hasForbiddenHeader forbiddenControlHeaders)
  expect ctx (label ++ ".forbidden_header_detector_control_each")
    (forbiddenHeaderNames.all fun name => hasForbiddenHeader [(name, "synthetic")])
  let allowedControlHeaders : List (String × String) :=
    [("Content-Type", "application/json"), ("Content-Length", "8"),
     ("Connection", "close"), ("X-Request-Id", "synthetic-control")]
  expect ctx (label ++ ".allowed_header_detector_negative_control")
    (!hasForbiddenHeader allowedControlHeaders)
  expectHeaderPresenceDetectorControls ctx label
  match expectedRequestId? with
  | some value => expectHeader ctx label response "X-Request-Id" value
  | none => expectHeaderAbsent ctx label response "X-Request-Id"
  expectHeaderAbsent ctx label response "Retry-After"

private def scenarioCredentialOrdering (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  setScenario ctx "success"
  let before ← snapshot ctx
  let body ← bodyFixture ctx "success_chat.json"
  let base := defaultHeaders ctx body
  let missingAuth := rawRequest ctx body (removeHeader base "Authorization")
  let response1 ← sendRaw ctx missingAuth
  assertError ctx "credential-ordering.missing-auth" response1 401 "unauthorized"
    "authentication_error" none
  let malformedBody ← bodyFixture ctx "invalid_json.json"
  let response2 ← sendRaw ctx (rawRequest ctx malformedBody
    (defaultHeaders ctx malformedBody))
  assertError ctx "credential-ordering.invalid-json" response2 400 "invalid_json"
    "invalid_request_error" none
  let unknownBody :=
    "{\"model\":\"deepseek-unknown\",\"messages\":[{\"role\":\"user\",\"content\":\"unknown\"}]}".toUTF8
  let response3 ← sendRaw ctx (rawRequest ctx unknownBody (defaultHeaders ctx unknownBody))
  assertError ctx "credential-ordering.unknown-deployment" response3 404
    "deployment_not_found" "invalid_request_error" none
  let streamBody ← bodyFixture ctx "stream_true.json"
  let response4 ← sendRaw ctx (rawRequest ctx streamBody (defaultHeaders ctx streamBody))
  assertError ctx "credential-ordering.stream-mode" response4 400 "unsupported_mode"
    "invalid_request_error" (some "stream")
  expectNoProvider ctx "credential-ordering" before
  let successBody ← bodyFixture ctx "responses/success.json"
  let acceptedBefore ← snapshot ctx
  let accepted ← sendValid ctx body
  assertSuccess ctx "credential-ordering.accepted" accepted successBody
  expectDispatched ctx "credential-ordering.accepted" acceptedBefore
  checkUpstreamRequest ctx "credential-ordering.accepted" (acceptedBefore.2 + 1) body

private def scenarioUpstreamMalformed (ctx : CheckState) : IO Unit := do
  setScenario ctx "malformed"
  let body ← bodyFixture ctx "success_chat.json"
  let before ← snapshot ctx
  let response ← sendValid ctx body
  assertError ctx "upstream-malformed" response 502 "upstream_failed" "server_error" none
  expectDispatched ctx "upstream-malformed" before
  let responseText := (String.fromUTF8? response.body).getD ""
  let malformedText ← readFixtureText ctx "responses/malformed.json"
  expect ctx "upstream-malformed.marker_detector_control"
    (containsSubstr malformedText "not-valid-json-provider-marker")
  expect ctx "upstream-malformed.marker_absent"
    (!containsSubstr responseText "not-valid-json-provider-marker")

private def scenarioUpstreamDeadline (ctx : CheckState) : IO Unit := do
  setScenario ctx "deadline"
  let body ← bodyFixture ctx "success_chat.json"
  let before ← snapshot ctx
  let response ← sendValid ctx body
  assertError ctx "upstream-deadline" response 504 "upstream_deadline_exceeded"
    "server_error" none
  expectDispatched ctx "upstream-deadline" before

private def scenarioUpstreamOversized (ctx : CheckState) : IO Unit := do
  setScenario ctx "oversized"
  let body ← bodyFixture ctx "success_chat.json"
  let before ← snapshot ctx
  let response ← sendValid ctx body
  assertError ctx "upstream-oversized" response 502 "upstream_failed" "server_error" none
  expectDispatched ctx "upstream-oversized" before
  let responseText := (String.fromUTF8? response.body).getD ""
  expect ctx "upstream-oversized.payload_absent"
    (!containsSubstr responseText "oversized-synthetic")

private def scenarioUpstreamTransport (ctx : CheckState) : IO Unit := do
  setScenario ctx "success"
  let body :=
    "{\"model\":\"deepseek-closed\",\"messages\":[{\"role\":\"user\",\"content\":\"closed\"}]}".toUTF8
  let before ← snapshot ctx
  let response ← sendValid ctx body
  assertError ctx "upstream-transport" response 502 "upstream_failed" "server_error" none
  expectNat ctx "upstream-transport.credential_lookup_count" (before.1 + 1)
    (← ctx.lookups.get)
  expectNat ctx "upstream-transport.upstream_request_count" before.2
    (← stubRequestCount ctx)

private def scenarioCredentialFailure (ctx : CheckState) (label mode : String) : IO Unit := do
  ctx.storeMode.set mode
  setScenario ctx "success"
  let body ← bodyFixture ctx "success_chat.json"
  let before ← snapshot ctx
  let response ← sendValid ctx body
  assertError ctx label response 500 "provider_credential_failed" "server_error" none
  expectNat ctx (label ++ ".credential_lookup_count") (before.1 + 1)
    (← ctx.lookups.get)
  expectNat ctx (label ++ ".upstream_request_count") before.2
    (← stubRequestCount ctx)

private def scenarioCapacity (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  setScenario ctx "slow-success"
  let body ← bodyFixture ctx "success_chat.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  let before ← snapshot ctx
  let request := rawRequest ctx body (defaultHeaders ctx body)
  let task ← IO.asTask (tcpExchangeRaw ctx.port request) _root_.Task.Priority.dedicated
  let arrived ← waitForRequestCount ctx (before.2 + 1) 2000
  expect ctx "capacity.first_dispatched" arrived
  let secondResponse ← sendValid ctx body
  assertError ctx "capacity" secondResponse 502 "upstream_failed" "server_error" none
  expectNat ctx "capacity.capacity_refusal_lookup_count" (before.1 + 1)
    (← ctx.lookups.get)
  expectNat ctx "capacity.single_upstream_request" (before.2 + 1)
    (← stubRequestCount ctx)
  IO.FS.writeFile (ctx.syncDir ++ "/capacity-release") "go\n"
  let firstOutcome ← IO.wait task
  match firstOutcome with
  | .ok (.ok bytes) =>
      let firstResponse := parseResponse bytes
      assertSuccess ctx "capacity.first_request" firstResponse successBody
  | .ok (.error detail) =>
      recordFailure ctx s!"capacity.first_request.transport: {detail}"
  | .error error =>
      recordFailure ctx s!"capacity.first_request.task: {error}"
  expectNat ctx "capacity.final_lookup_count" (before.1 + 1) (← ctx.lookups.get)
  expectNat ctx "capacity.final_upstream_request_count" (before.2 + 1)
    (← stubRequestCount ctx)
  checkUpstreamRequest ctx "capacity.first_request" (before.2 + 1) body

private def makeConfig (ctx : CheckState) (readDeadline : Nat := 30000) :
    IO GatewayConfig := do
  match StaticBearer.ofString bearerSecret with
  | .error error => throw (IO.userError s!"static bearer refused: {reprStr error}")
  | .ok bearer =>
      match buildDeployments ctx.stubPort with
      | .error error => throw (IO.userError s!"deployment build failed: {reprStr error}")
      | .ok deployments =>
          match GatewayConfig.create deployments bearer
              (makeCredentialStore ctx.lookups ctx.storeMode) ctx.hooks ctx.clock
              (requestLimits := { maxBodyBytes := maxBodyBytes })
              (maxResponseBytes := maxResponseBytes)
              (maxInFlight := 1)
              (exchangeDeadlineMs := exchangeDeadlineMs)
              (readDeadlineMs := readDeadline)
              (caFile := some ctx.caFile) with
          | .ok config => pure config
          | .error error => throw (IO.userError s!"gateway config refused: {reprStr error}")

/-! ## Expect: 100-continue refusal and bounded ingress body read deadline -/

private def statusLineIs100 (line : String) : Bool :=
  line.startsWith "HTTP/" &&
    (match line.splitOn " " with
     | _ :: code :: _ => code == "100"
     | _ => false)

private def statusLine100Count (bytes : ByteArray) : Nat :=
  match String.fromUTF8? bytes with
  | none => 0
  | some text =>
      (text.splitOn "\r\n").foldl (fun count line =>
        if statusLineIs100 line then count + 1 else count) 0

private def rawStatusLine (bytes : ByteArray) : String :=
  match String.fromUTF8? bytes with
  | none => ""
  | some text => (text.splitOn "\r\n").headD ""

private def expectContinueDetectorControl (ctx : CheckState) : IO Unit := do
  let synthetic := "HTTP/1.1 100 Continue\r\n\r\n".toUTF8
  expectNat ctx "route-expect-continue-refusal.continue_status_line_detector_control"
    1 (statusLine100Count synthetic)
  expectNat ctx "route-expect-continue-refusal.continue_parser_control"
    100 (parseResponse synthetic).status

private def expectContinueRefusalRow (ctx : CheckState) (label : String)
    (request : ByteArray) : IO Unit := do
  setScenario ctx "success"
  let before ← snapshot ctx
  match ← tcpExchangeRaw ctx.port request with
  | .error detail =>
      recordFailure ctx s!"{label}.transport: {detail}"
  | .ok bytes =>
      let response := parseResponse bytes
      expectNat ctx (label ++ ".status") 417 response.status
      expectNat ctx (label ++ ".content_length_count") 1
        (headerValues response "content-length").length
      expectEq ctx (label ++ ".content_length") "0"
        ((headerValue? response "content-length").getD "")
      expectNat ctx (label ++ ".connection_count") 1
        (headerValues response "connection").length
      expectEq ctx (label ++ ".connection") "close"
        ((headerValue? response "connection").getD "")
      expectEq ctx (label ++ ".status_line") "HTTP/1.1 417 " (rawStatusLine bytes)
      expect ctx (label ++ ".empty_body") response.body.isEmpty
      expectNat ctx (label ++ ".continue_status_line_count") 0 (statusLine100Count bytes)
      match Http.Wire.findHeadEnd bytes with
      | none => recordFailure ctx s!"{label}.response_head_missing"
      | some headEnd =>
          expect ctx (label ++ ".connection_closed") (bytes.size == headEnd + 4)
  expectNoProvider ctx label before

private def scenarioExpectContinueRefusal (ctx : CheckState) : IO Unit := do
  let body ← bodyFixture ctx "success_chat.json"
  let base := defaultHeaders ctx body
  let expectHeaders := base ++ [("Expect", "100-continue")]
  expectContinueDetectorControl ctx
  expectContinueRefusalRow ctx "route-expect-continue-refusal.with_bearer"
    (rawRequest ctx body expectHeaders)
  expectContinueRefusalRow ctx "route-expect-continue-refusal.without_bearer"
    (rawRequest ctx body (removeHeader expectHeaders "Authorization"))

private def scenarioExpectNoHeaderControl (ctx : CheckState) : IO Unit := do
  setScenario ctx "success"
  let body ← bodyFixture ctx "success_chat.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  let before ← snapshot ctx
  let response ← sendValid ctx body
  assertSuccess ctx "route-expect-no-header-control" response successBody
  expectDispatched ctx "route-expect-no-header-control" before
  checkUpstreamRequest ctx "route-expect-no-header-control" (before.2 + 1) body

private def smallDeadlineMs : Nat := 250
private def deadlineSettleCapMs : Nat := 5000

private def deadlineHeaders (port : Nat) (body : ByteArray) : List (String × String) := [
  ("Host", s!"127.0.0.1:{port}"),
  ("Content-Type", "application/json"),
  ("Authorization", "Bearer " ++ bearerSecret),
  ("Content-Length", toString body.size),
  ("Connection", "close")
]

private def sendStalledBodyHead (port : Nat) : IO (Except String ByteArray) :=
  let headers := [
    ("Host", s!"127.0.0.1:{port}"),
    ("Content-Type", "application/json"),
    ("Authorization", "Bearer " ++ bearerSecret),
    ("Content-Length", "100"),
    ("Connection", "close")
  ]
  tcpExchangeRaw port (buildRequest "POST" chatCompletionsPath "HTTP/1.1" headers
    ByteArray.empty)

private def deadlineControlRow (ctx : CheckState) (port : Nat) (label : String) :
    IO Unit := do
  setScenario ctx "success"
  let body ← bodyFixture ctx "success_chat.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  let before ← snapshot ctx
  let request := buildRequest "POST" chatCompletionsPath "HTTP/1.1"
    (deadlineHeaders port body) body
  match ← tcpExchangeRaw port request with
  | .error detail =>
      recordFailure ctx s!"{label}.transport: {detail}"
  | .ok bytes =>
      let response := parseResponse bytes
      assertSuccess ctx label response successBody
      expectDispatched ctx label before
      checkUpstreamRequest ctx label (before.2 + 1) body

private def withSmallDeadlineRoute (ctx : CheckState) (action : Nat → IO Unit) :
    IO Unit := do
  let config ← makeConfig ctx smallDeadlineMs
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  emit "small_deadline_port" (toString port)
  action port
  let stopped ← try
      server.stop
    catch error =>
      recordFailure ctx s!"small_deadline_server_stop: {error}"
      pure (.ok ())
  match stopped with
  | .ok () => pure ()
  | .error error =>
      recordFailure ctx s!"small_deadline_server_outcome: {error}"

private def scenarioBodyReadDeadlineStalled (ctx : CheckState) : IO Unit := do
  setScenario ctx "success"
  withSmallDeadlineRoute ctx fun port => do
    let before ← snapshot ctx
    let startNs ← IO.monoNanosNow
    let task ← IO.asTask (sendStalledBodyHead port) _root_.Task.Priority.dedicated
    let mut settled ← IO.hasFinished task
    let mut elapsedMs : Nat := 0
    while !settled && elapsedMs < deadlineSettleCapMs do
      IO.sleep 10
      settled ← IO.hasFinished task
      let nowNs ← IO.monoNanosNow
      elapsedMs := (nowNs - startNs) / 1000000
    let endNs ← IO.monoNanosNow
    let finalElapsedMs := (endNs - startNs) / 1000000
    emit "body_read_deadline_stalled_elapsed_ms" (toString finalElapsedMs)
    expect ctx "body-read-deadline-stalled.settled_within_5000ms"
      (settled && finalElapsedMs < deadlineSettleCapMs)
    if settled then
      match ← IO.wait task with
      | .error error =>
          recordFailure ctx s!"body-read-deadline-stalled.task: {error}"
      | .ok (.error detail) =>
          recordFailure ctx s!"body-read-deadline-stalled.transport: {detail}"
      | .ok (.ok bytes) =>
          let response := parseResponse bytes
          if response.status == 400 then
            assertError ctx "body-read-deadline-stalled" response 400 "invalid_body"
              "invalid_request_error" none
            match Http.Wire.findHeadEnd bytes with
            | none =>
                recordFailure ctx "body-read-deadline-stalled.response_head_missing"
            | some headEnd =>
                expect ctx "body-read-deadline-stalled.response_closed_after_body"
                  (bytes.size == headEnd + 4 + response.body.size)
          else
            expect ctx "body-read-deadline-stalled.closed_without_status"
              (response.status == 0)
    expectNoProvider ctx "body-read-deadline-stalled" before
    deadlineControlRow ctx port "body-read-deadline-stalled.control"

private def scenarioBodyReadDeadlineControl (ctx : CheckState) : IO Unit := do
  withSmallDeadlineRoute ctx fun port =>
    deadlineControlRow ctx port "body-read-deadline-control"

private def runScenario (ctx : CheckState) (name : String) : IO Unit := do
  emit "scenario" name
  match name with
  | "route-method" => scenarioRouteMethod ctx
  | "route-target" => scenarioRouteTarget ctx
  | "route-version" => scenarioRouteVersion ctx
  | "route-headers" => scenarioRouteHeaders ctx
  | "media-type-charset" => scenarioContentTypeCharset ctx
  | "auth-missing" | "auth-duplicate" | "auth-malformed" | "auth-wrong" =>
      scenarioAuth ctx
  | "auth-accepted" => scenarioAuthAccepted ctx
  | "admission" | "admission-invalid-json" | "admission-non-object"
  | "admission-duplicate-key" | "admission-escaped-duplicate"
  | "admission-routing-override" | "admission-privileged-mode"
  | "admission-stream-mode" | "admission-empty-body" =>
      scenarioAdmission ctx
  | "body-limit-exact" => scenarioBodyLimitExact ctx
  | "body-limit-too-large" => scenarioBodyLimitTooLarge ctx
  | "body-limit-streamed" => scenarioBodyLimitStreamed ctx
  | "body-trailers" => scenarioBodyTrailers ctx
  | "unknown-extension" => scenarioAcceptedFixture ctx "unknown-extension" "unknown_extensions.json"
  | "trailing-whitespace" => scenarioAcceptedFixture ctx "trailing-whitespace" "trailing_whitespace.json"
  | "deployment" | "deployment-reasoner" | "deployment-unknown" | "deployment-rewrite" =>
      scenarioDeployment ctx
  | "deployment-duplicate-key" => scenarioDeploymentDuplicate ctx
  | "forwarding" | "response-headers-strip" => scenarioForwarding ctx
  | "response-no-content-type" => scenarioResponseNoContentType ctx
  | "upstream-provider-error" => scenarioUpstreamError ctx "upstream-provider-error" "provider-error" 502 "upstream_failed" "server_error"
  | "upstream-status-400" => scenarioUpstreamError ctx "upstream-status-400" "status-400" 400 "synthetic_provider_code" "invalid_request_error"
  | "upstream-status-422" => scenarioUpstreamError ctx "upstream-status-422" "status-422" 422 "synthetic_provider_code" "invalid_request_error"
  | "upstream-status-429" => scenarioUpstreamError ctx "upstream-status-429" "status-429" 429 "synthetic_provider_code" "invalid_request_error"
  | "upstream-status-422-type-only" => scenarioUpstreamError ctx "upstream-status-422-type-only" "status-422-type-only" 422 "synthetic_provider_type" "invalid_request_error"
  | "upstream-status-400-unsafe-code" => scenarioUpstreamError ctx "upstream-status-400-unsafe-code" "status-400-unsafe-code" 400 "upstream_error" "invalid_request_error"
  | "upstream-status-401" => scenarioUpstreamError ctx "upstream-status-401" "status-401" 502 "upstream_credential_failed" "server_error"
  | "upstream-status-403" => scenarioUpstreamError ctx "upstream-status-403" "status-403" 502 "upstream_credential_failed" "server_error"
  | "upstream-status-500" => scenarioUpstreamError ctx "upstream-status-500" "status-500" 500 "synthetic_provider_code" "server_error"
  | "upstream-status-500-long-code" => scenarioUpstreamError ctx "upstream-status-500-long-code" "status-500-long-code" 500 "upstream_error" "server_error"
  | "upstream-status-503" => scenarioUpstreamError ctx "upstream-status-503" "status-503" 503 "synthetic_provider_code" "server_error"
  | "upstream-status-429-retry" =>
      scenarioUpstreamHeaderPreserved ctx "upstream-status-429-retry" "status-429-retry"
        429 "synthetic_provider_code" "invalid_request_error"
        (some "synthetic-request-id-429") (some "120")
  | "upstream-status-503-retry-date" =>
      scenarioUpstreamHeaderPreserved ctx "upstream-status-503-retry-date"
        "status-503-retry-date" 503 "synthetic_provider_code" "server_error"
        (some "synthetic-request-id-503") (some "Wed, 21 Oct 2026 07:28:00 GMT")
  | "upstream-status-429-retry-invalid" => do
      setScenario ctx "status-429-retry-invalid"
      let body ← bodyFixture ctx "success_chat.json"
      let before ← snapshot ctx
      let response ← sendValid ctx body
      assertError ctx "upstream-status-429-retry-invalid" response 429
        "synthetic_provider_code" "invalid_request_error" none
      expectDispatched ctx "upstream-status-429-retry-invalid" before
      expectHeaderAbsent ctx "upstream-status-429-retry-invalid" response "Retry-After"
      expectHeaderAbsent ctx "upstream-status-429-retry-invalid" response "X-Request-Id"
  | "upstream-status-429-retry-oversized" => do
      setScenario ctx "status-429-retry-oversized"
      let body ← bodyFixture ctx "success_chat.json"
      let before ← snapshot ctx
      let response ← sendValid ctx body
      assertError ctx "upstream-status-429-retry-oversized" response 429
        "synthetic_provider_code" "invalid_request_error" none
      expectDispatched ctx "upstream-status-429-retry-oversized" before
      expectHeaderAbsent ctx "upstream-status-429-retry-oversized" response "Retry-After"
      expectHeaderAbsent ctx "upstream-status-429-retry-oversized" response "X-Request-Id"
  | "upstream-status-500-retry" => do
      setScenario ctx "status-500-retry"
      let body ← bodyFixture ctx "success_chat.json"
      let before ← snapshot ctx
      let response ← sendValid ctx body
      assertError ctx "upstream-status-500-retry" response 500
        "synthetic_provider_code" "server_error" none
      expectDispatched ctx "upstream-status-500-retry" before
      expectHeaderAbsent ctx "upstream-status-500-retry" response "Retry-After"
      expectHeaderAbsent ctx "upstream-status-500-retry" response "X-Request-Id"
  | "forward-x-request-id-valid" => do
      scenarioForwardingHeaderScenario ctx "forward-x-request-id-valid"
        "headers-x-request-id-valid" (some "synthetic-request-id-200")
  | "forward-x-request-id-invalid" => do
      scenarioForwardingHeaderScenario ctx "forward-x-request-id-invalid"
        "headers-x-request-id-invalid" none
  | "forward-x-request-id-oversized" => do
      scenarioForwardingHeaderScenario ctx "forward-x-request-id-oversized"
        "headers-x-request-id-oversized" none
  | "upstream-malformed" => scenarioUpstreamMalformed ctx
  | "upstream-deadline" => scenarioUpstreamDeadline ctx
  | "upstream-oversized" => scenarioUpstreamOversized ctx
  | "upstream-transport" => scenarioUpstreamTransport ctx
  | "credential-missing" => scenarioCredentialFailure ctx "credential-missing" "missing"
  | "credential-refused" => scenarioCredentialFailure ctx "credential-refused" "refused"
  | "credential-throws" => scenarioCredentialFailure ctx "credential-throws" "throw"
  | "credential-ordering" => scenarioCredentialOrdering ctx
  | "capacity" => scenarioCapacity ctx
  | "route-expect-continue-refusal" => scenarioExpectContinueRefusal ctx
  | "route-expect-no-header-control" => scenarioExpectNoHeaderControl ctx
  | "body-read-deadline-stalled" => scenarioBodyReadDeadlineStalled ctx
  | "body-read-deadline-control" => scenarioBodyReadDeadlineControl ctx
  | _ => recordFailure ctx s!"unknown scenario {name}"

private def individualScenarios : List String := [
  "route-method", "route-target", "route-version", "route-headers",
  "media-type-charset",
  "route-expect-continue-refusal", "route-expect-no-header-control",
  "auth-missing", "auth-accepted",
  "admission",
  "body-limit-exact", "body-limit-too-large", "body-limit-streamed",
  "body-trailers",
  "body-read-deadline-stalled", "body-read-deadline-control",
  "unknown-extension", "trailing-whitespace",
  "deployment", "deployment-duplicate-key",
  "forwarding", "response-no-content-type",
  "forward-x-request-id-valid", "forward-x-request-id-invalid",
  "forward-x-request-id-oversized",
  "upstream-provider-error", "upstream-status-400", "upstream-status-422",
  "upstream-status-429", "upstream-status-422-type-only",
  "upstream-status-400-unsafe-code", "upstream-status-401", "upstream-status-403",
  "upstream-status-500", "upstream-status-500-long-code", "upstream-status-503",
  "upstream-status-429-retry", "upstream-status-503-retry-date",
  "upstream-status-429-retry-invalid", "upstream-status-429-retry-oversized",
  "upstream-status-500-retry",
  "upstream-malformed", "upstream-deadline",
  "upstream-oversized", "upstream-transport",
  "credential-missing", "credential-refused", "credential-throws",
  "credential-ordering",
  "capacity"
]

private def addUnique (items : List String) (item : String) : List String :=
  if items.contains item then items else items ++ [item]

private def expandScenario (name : String) : List String :=
  match name with
  | "route" => ["route-method", "route-target", "route-version", "route-headers",
      "media-type-charset"]
  | "auth" => ["auth-missing", "auth-accepted"]
  | "admission" => ["admission", "body-limit-exact", "body-limit-too-large",
      "body-limit-streamed", "body-trailers", "unknown-extension",
      "trailing-whitespace"]
  | "deployment" => ["deployment", "deployment-duplicate-key"]
  | "forwarding" => ["forwarding", "response-no-content-type", "unknown-extension",
      "trailing-whitespace", "forward-x-request-id-valid",
      "forward-x-request-id-invalid", "forward-x-request-id-oversized"]
  | "headers" => ["forwarding", "response-no-content-type",
      "forward-x-request-id-valid", "forward-x-request-id-invalid",
      "forward-x-request-id-oversized"]
  | "upstream-errors" => ["upstream-provider-error", "upstream-status-400",
      "upstream-status-422", "upstream-status-429", "upstream-status-422-type-only",
      "upstream-status-400-unsafe-code", "upstream-status-401", "upstream-status-403",
      "upstream-status-500", "upstream-status-500-long-code", "upstream-status-503",
      "upstream-status-429-retry", "upstream-status-503-retry-date",
      "upstream-status-429-retry-invalid", "upstream-status-429-retry-oversized",
      "upstream-status-500-retry", "upstream-malformed", "upstream-deadline",
      "upstream-oversized", "upstream-transport"]
  | "credential" => ["credential-missing", "credential-refused", "credential-throws",
      "credential-ordering", "upstream-status-401", "upstream-status-403"]
  | "expect" => ["route-expect-continue-refusal", "route-expect-no-header-control"]
  | "body-deadline" => ["body-read-deadline-stalled", "body-read-deadline-control"]
  | "all" => individualScenarios
  | other => [other]

private def resolveScenarios (names : List String) : List String :=
  names.foldl (fun acc name =>
    (expandScenario name).foldl (fun acc' item => addUnique acc' item) acc) []

def run (args : List String) : IO UInt32 := do
  match args with
  | stubPortText :: caFile :: fixturesDir :: syncDir :: requested =>
      match stubPortText.toNat? with
      | none =>
          IO.eprintln s!"invalid stub port: {stubPortText}"
          pure 2
      | some stubPort =>
          let hooks ← LeanIn.Runtime.Hooks.new
          let clock := LeanIn.Runtime.Clock.live hooks
          let lookups ← IO.mkRef (0 : Nat)
          let storeMode ← IO.mkRef "ok"
          let failures ← IO.mkRef (#[] : Array String)
          let config ← makeConfig {
            port := 0
            stubPort := stubPort
            caFile := caFile
            fixturesDir := fixturesDir
            syncDir := syncDir
            lookups := lookups
            storeMode := storeMode
            failures := failures
            hooks := hooks
            clock := clock
          }
          let server ← Route.start config 0 2
          let port := Route.socketPort server.address
          let ctx : CheckState := {
            port := port
            stubPort := stubPort
            caFile := caFile
            fixturesDir := fixturesDir
            syncDir := syncDir
            lookups := lookups
            storeMode := storeMode
            failures := failures
            hooks := hooks
            clock := clock
          }
          emit "gateway_port" (toString port)
          let chosen :=
            if requested.isEmpty then individualScenarios
            else resolveScenarios requested
          for scenario in chosen do
            runScenario ctx scenario
          let stopped ← try
              server.stop
            catch error =>
              recordFailure ctx s!"server_stop: {error}"
              pure (.ok ())
          match stopped with
          | .ok () => pure ()
          | .error error =>
              recordFailure ctx s!"server_outcome: {error}"
          let failed ← failures.get
          for failure in failed do
            IO.println s!"failure={failure}"
          emit "failed_assertions" (toString failed.size)
          emit "check_passed" (toString failed.isEmpty)
          (← IO.getStdout).flush
          pure (if failed.isEmpty then 0 else 1)
  | _ =>
      IO.eprintln "usage: gateway-check <stubPort> <caFile> <fixturesDir> <syncDir> [scenario ...]"
      pure 2

end GatewayCheck

def main (args : List String) : IO UInt32 := GatewayCheck.run args
