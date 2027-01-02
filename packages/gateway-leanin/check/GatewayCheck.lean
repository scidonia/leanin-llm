/-
  Behavior check for the loopback DeepSeek, OpenAI Chat and OpenAI Responses gateway routes
  (`gateway-check`).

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
abbrev openAIProviderSecret : String := "sk-synthetic-gateway-openai-key"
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
  openAILookups : IO.Ref Nat
  openAIStoreMode : IO.Ref String
  failures : IO.Ref (Array String)
  records : IO.Ref (Array Delivery.GatewayExchangeRecord)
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

private partial def waitForCondition (condition : IO Bool) : Nat → IO Bool
  | 0 => condition
  | n + 1 => do
      if ← condition then
        pure true
      else do
        IO.sleep 5
        waitForCondition condition n

private partial def waitForPath (path : String) : Nat → IO Bool
  | 0 => System.FilePath.pathExists path
  | n + 1 => do
      if ← System.FilePath.pathExists path then
        pure true
      else do
        IO.sleep 5
        waitForPath path n

private def waitForStubField (ctx : CheckState) (number : Nat) (field expected : String)
    (attempts : Nat) : IO Bool :=
  waitForCondition (do
    let value ← stubField ctx number field
    pure (value == expected)) attempts

private def removeIfExists (path : String) : IO Unit := do
  if ← System.FilePath.pathExists path then
    try IO.FS.removeFile path catch _ => pure ()

private def readSyncText (ctx : CheckState) (name : String) : IO String := do
  try IO.FS.readFile (ctx.syncDir ++ "/" ++ name) catch _ => pure ""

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

private def headerValuesOf (headers : List (String × String)) (name : String) : List String :=
  headers.filterMap fun (n, v) =>
    if n.toLower == name.toLower then some v else none

private def headerValueOf (headers : List (String × String)) (name : String) : Option String :=
  match headerValuesOf headers name with
  | [value] => some value
  | _ => none

private def headerValues (response : ParsedResponse) (name : String) : List String :=
  headerValuesOf response.headers name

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

private def streamingForbiddenHeaderNames : List String :=
  ["set-cookie", "location", "www-authenticate", "x-powered-by", "x-upstream-route",
   "content-encoding", "retry-after", "content-length"]

private def hasForbiddenStreamingHeader (headers : List (String × String)) : Bool :=
  headers.any fun (name, _) => streamingForbiddenHeaderNames.contains name.toLower

private structure StreamParsedResponse where
  status : Nat := 0
  headers : List (String × String) := []
  decoded : ByteArray := ByteArray.empty
  transferEncoding : String := ""
  terminalChunk : Bool := false
  complete : Bool := false
  headPresent : Bool := false
deriving Repr

private def hexDigitValue (b : UInt8) : Option Nat :=
  let n := b.toNat
  if 48 ≤ n && n ≤ 57 then some (n - 48)
  else if 65 ≤ n && n ≤ 70 then some (n - 55)
  else if 97 ≤ n && n ≤ 102 then some (n - 87)
  else none

private def parseHexRange (bytes : ByteArray) (start stop : Nat) : Option Nat :=
  if start >= stop then none
  else
    let rec go (i acc : Nat) : Option Nat :=
      if i >= stop then some acc
      else
        match hexDigitValue (bytes.get! i) with
        | some digit => go (i + 1) (acc * 16 + digit)
        | none => none
    go start 0

private partial def decodeChunkedBytes (raw : ByteArray) (pos : Nat) (acc : ByteArray) :
    ByteArray × Bool × Bool :=
  let findCRLF (i : Nat) : Option Nat :=
    let rec go (j : Nat) : Option Nat :=
      if j + 1 >= raw.size then none
      else if raw.get! j == 13 && raw.get! (j + 1) == 10 then some j
      else go (j + 1)
    go i
  match findCRLF pos with
  | none => (acc, false, false)
  | some lineEnd =>
      match parseHexRange raw pos lineEnd with
      | none => (acc, false, false)
      | some size =>
          let dataStart := lineEnd + 2
          if size == 0 then
            if dataStart + 2 <= raw.size && raw.get! dataStart == 13 &&
                raw.get! (dataStart + 1) == 10 then
              (acc, true, true)
            else
              (acc, false, false)
          else
            let dataEnd := dataStart + size
            if dataEnd + 2 > raw.size then
              (acc, false, false)
            else if raw.get! dataEnd != 13 || raw.get! (dataEnd + 1) != 10 then
              (acc, false, false)
            else
              decodeChunkedBytes raw (dataEnd + 2) (acc ++ raw.extract dataStart dataEnd)

private def parseStreamResponse (bytes : ByteArray) : StreamParsedResponse :=
  match Http.Wire.findHeadEnd bytes with
  | none => {}
  | some headEnd =>
      match String.fromUTF8? (bytes.extract 0 headEnd) with
      | none => {}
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
              let teValues := headerValuesOf headers "transfer-encoding"
              let te :=
                if teValues.isEmpty then ""
                else String.intercalate "," (teValues.map fun value => value.toLower)
              let rawBody := bytes.extract (headEnd + 4) bytes.size
              let isChunked := containsSubstr te "chunked"
              let (decoded, terminal, complete) :=
                if isChunked then decodeChunkedBytes rawBody 0 ByteArray.empty
                else (rawBody, false, false)
              { status := status
                headers := headers
                decoded := decoded
                transferEncoding := te
                terminalChunk := terminal
                complete := complete
                headPresent := true }
          | [] => {}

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

private partial def waitTaskBounded {α : Type} (task : _root_.Task (Except IO.Error α))
    (capMs : Nat) : IO (Option (Except IO.Error α)) := do
  let startNs ← IO.monoNanosNow
  let rec loop : IO (Option (Except IO.Error α)) := do
    if ← IO.hasFinished task then
      match ← IO.wait task with
      | .ok value => pure (some (.ok value))
      | .error error => pure (some (.error error))
    else
      let nowNs ← IO.monoNanosNow
      if (nowNs - startNs) / 1000000 >= capMs then
        pure none
      else do
        IO.sleep 5
        loop
  loop

private def tcpExchangeRawBounded (port : Nat) (request : ByteArray) (capMs : Nat) :
    IO (Option (Except String ByteArray)) := do
  let task ← IO.asTask (tcpExchangeRaw port request) _root_.Task.Priority.dedicated
  match ← waitTaskBounded task capMs with
  | none => pure none
  | some (.ok (.ok bytes)) => pure (some (.ok bytes))
  | some (.ok (.error detail)) => pure (some (.error detail))
  | some (.error error) => pure (some (.error (toString error)))

private def incrementalStreamRequest (port : Nat) (request : ByteArray)
    (reached : ByteArray → Bool) (onReach : IO Unit) (closeOnReach : Bool) :
    LeanIn.Task.EAsync IO.Error ByteArray := do
  let client ← liftNet
    (LeanIn.Net.Tcp.connectAddr (LeanIn.Runtime.loopback port.toUInt16))
  LeanIn.Net.Tcp.send client request
  let mut raw := ByteArray.empty
  let mut reachedNow := false
  let mut reading := true
  while reading do
    let next ← LeanIn.Net.Tcp.recv client 65536
      (some (Std.Time.Millisecond.Offset.ofNat 5000))
    match next with
    | none => reading := false
    | some bytes =>
        raw := raw ++ bytes
        if !reachedNow then
          let decoded := (parseStreamResponse raw).decoded
          if reached decoded then
            reachedNow := true
            if closeOnReach then
              try
                let _ ← LeanIn.Net.Tcp.close client
                pure ()
              catch _ => pure ()
            LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO onReach)
            if closeOnReach then reading := false
  try
    let _ ← LeanIn.Net.Tcp.close client
    pure ()
  catch _ => pure ()
  pure raw

private def tcpIncrementalRaw (port : Nat) (request : ByteArray)
    (reached : ByteArray → Bool) (onReach : IO Unit) (closeOnReach : Bool) :
    IO (Except String ByteArray) := do
  let clientExecutor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome ← try
      LeanIn.Runtime.withCarrierLoop fun loop => do
        let result : Except IO.Error ByteArray ← try
            LeanIn.Runtime.runOn loop clientExecutor
              (incrementalStreamRequest port request reached onReach closeOnReach)
          catch error => pure (.error error)
        try clientExecutor.stop catch _ => pure ()
        pure result
    catch error =>
      try clientExecutor.stop catch _ => pure ()
      pure (.error error)
  match outcome with
  | .ok bytes => pure (.ok bytes)
  | .error error => pure (.error (toString error))

private def tcpIncrementalRawBounded (port : Nat) (request : ByteArray)
    (reached : ByteArray → Bool) (onReach : IO Unit) (closeOnReach : Bool)
    (capMs : Nat) : IO (Option (Except String ByteArray)) := do
  let task ← IO.asTask (tcpIncrementalRaw port request reached onReach closeOnReach)
    _root_.Task.Priority.dedicated
  match ← waitTaskBounded task capMs with
  | none => pure none
  | some (.ok (.ok bytes)) => pure (some (.ok bytes))
  | some (.ok (.error detail)) => pure (some (.error detail))
  | some (.error error) => pure (some (.error (toString error)))

private def isBytePrefix (preBytes full : ByteArray) : Bool :=
  preBytes.size <= full.size && preBytes == full.extract 0 preBytes.size

private def decodedContainsAscii (needle : String) (bytes : ByteArray) : Bool :=
  containsSubstr ((String.fromUTF8? bytes).getD "") needle

private def sendStreamRawAtPort (ctx : CheckState) (port : Nat) (request : ByteArray) :
    IO StreamParsedResponse := do
  match ← tcpExchangeRaw port request with
  | .ok bytes => pure (parseStreamResponse bytes)
  | .error detail => do
      recordFailure ctx s!"stream_request_transport_error: {detail}"
      pure {}

private def sendStreamRaw (ctx : CheckState) (request : ByteArray) :
    IO StreamParsedResponse :=
  sendStreamRawAtPort ctx ctx.port request

private def buildRequest (method target version : String)
    (headers : List (String × String)) (body : ByteArray) : ByteArray :=
  let headLines :=
    (method ++ " " ++ target ++ " " ++ version) ::
      (headers.map fun (name, value) => name ++ ": " ++ value)
  let headText := String.intercalate "\r\n" headLines ++ "\r\n\r\n"
  headText.toUTF8 ++ body

private def defaultHeadersAtPort (port : Nat) (body : ByteArray) :
    List (String × String) := [
  ("Host", s!"127.0.0.1:{port}"),
  ("Content-Type", "application/json"),
  ("Authorization", "Bearer " ++ bearerSecret),
  ("Content-Length", toString body.size),
  ("Connection", "close")
]

private def defaultHeaders (ctx : CheckState) (body : ByteArray) :
    List (String × String) :=
  defaultHeadersAtPort ctx.port body

private def rawRequestAtPort (_ctx : CheckState) (port : Nat) (body : ByteArray) :
    ByteArray :=
  buildRequest "POST" chatCompletionsPath "HTTP/1.1" (defaultHeadersAtPort port body) body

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

private def assertStreamSuccess (ctx : CheckState) (label : String)
    (response : StreamParsedResponse) (expectedBody : ByteArray)
    (expectedContentType : String := "text/event-stream")
    (expectedRequestId? : Option String := none) : IO Unit := do
  expect ctx (label ++ ".head_present") response.headPresent
  expectNat ctx (label ++ ".status") 200 response.status
  expect ctx (label ++ ".body_identical") (response.decoded == expectedBody)
  expect ctx (label ++ ".complete") response.complete
  expect ctx (label ++ ".terminal_chunk") response.terminalChunk
  expectNat ctx (label ++ ".content_type_count") 1
    (headerValuesOf response.headers "content-type").length
  match headerValueOf response.headers "content-type" with
  | some value => expectEq ctx (label ++ ".content_type") expectedContentType value
  | none => recordFailure ctx (label ++ ".content_type_absent")
  expectNat ctx (label ++ ".transfer_encoding_count") 1
    (headerValuesOf response.headers "transfer-encoding").length
  let te := ((headerValueOf response.headers "transfer-encoding").getD "").toLower
  expect ctx (label ++ ".transfer_encoding_chunked") (containsSubstr te "chunked")
  expectNat ctx (label ++ ".content_length_absent_count") 0
    (headerValuesOf response.headers "content-length").length
  let names := response.headers.map fun (name, _) => name.toLower
  let allowed := ["content-type", "transfer-encoding", "connection", "x-request-id"]
  let unexpected := names.filter fun name => !allowed.contains name
  expect ctx (label ++ ".only_allowlisted_headers") unexpected.isEmpty
  let controlHeaders : List (String × String) :=
    streamingForbiddenHeaderNames.map fun name => (name, "synthetic")
  expect ctx (label ++ ".forbidden_header_detector_control")
    (hasForbiddenStreamingHeader controlHeaders)
  expect ctx (label ++ ".forbidden_header_detector_control_each")
    (streamingForbiddenHeaderNames.all fun name =>
      hasForbiddenStreamingHeader [(name, "synthetic")])
  expect ctx (label ++ ".allowed_header_detector_negative_control")
    (!hasForbiddenStreamingHeader
      [("Content-Type", "text/event-stream"), ("Transfer-Encoding", "chunked"),
       ("Connection", "close"), ("X-Request-Id", "synthetic-control")])
  expect ctx (label ++ ".no_forbidden_headers")
    (!hasForbiddenStreamingHeader response.headers)
  for forbidden in streamingForbiddenHeaderNames do
    expectNat ctx (label ++ "." ++ forbidden ++ "_absent_count") 0
      (headerValuesOf response.headers forbidden).length
  match expectedRequestId? with
  | some value =>
      expectNat ctx (label ++ ".x_request_id_count") 1
        (headerValuesOf response.headers "x-request-id").length
      expectEq ctx (label ++ ".x_request_id") value
        ((headerValueOf response.headers "x-request-id").getD "")
  | none =>
      expectNat ctx (label ++ ".x_request_id_absent_count") 0
        (headerValuesOf response.headers "x-request-id").length
  let bodyText := (String.fromUTF8? response.decoded).getD ""
  expect ctx (label ++ ".provider_secret_absent")
    (!containsSubstr bodyText providerSecret)
  expect ctx (label ++ ".provider_secret_detector_control")
    (containsSubstr ("Authorization: Bearer " ++ providerSecret) providerSecret)
  expect ctx (label ++ ".caller_bearer_absent")
    (!containsSubstr bodyText bearerSecret)
  expect ctx (label ++ ".caller_bearer_detector_control")
    (containsSubstr ("Authorization: Bearer " ++ bearerSecret) bearerSecret)

private def assertStreamError (ctx : CheckState) (label : String)
    (response : ParsedResponse) (status : Nat) (code : String) (errorType : String)
    (param : Option String := none) : IO Unit := do
  assertError ctx label response status code errorType param
  expectNat ctx (label ++ ".transfer_encoding_absent_count") 0
    (headerValues response "Transfer-Encoding").length
  expectNat ctx (label ++ ".x_request_id_absent_count") 0
    (headerValues response "X-Request-Id").length
  expectNat ctx (label ++ ".retry_after_absent_count") 0
    (headerValues response "Retry-After").length
  let text := (String.fromUTF8? response.body).getD ""
  let providerErrorText ← readFixtureText ctx "responses/provider_error.json"
  expect ctx (label ++ ".provider_marker_detector_control")
    (containsSubstr providerErrorText "provider-secret-marker")
  expect ctx (label ++ ".provider_marker_absent")
    (!containsSubstr text "provider-secret-marker")
  expect ctx (label ++ ".provider_url_absent")
    (!containsSubstr text "provider.invalid")
  expect ctx (label ++ ".provider_account_absent")
    (!containsSubstr text "account-9876")

private def observationOutcomeText : Llm.Lifecycle.AttemptOutcome → String
  | .success => "success"
  | .providerError status code =>
      "providerError:" ++ (toString status) ++ ":" ++ (toString code)
  | .malformedStream => "malformedStream"
  | .truncated => "truncated"
  | .limitBreach breach => "limitBreach:" ++ reprStr breach
  | .transportFailure => "transportFailure"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .refused _ => "refused"

private def deliveryOutcomeText : Delivery.DeliveryOutcome → String
  | .preCommitError => "preCommitError"
  | .notRun => "notRun"
  | .delivered => "delivered"
  | .closedEarly => "closedEarly"
  | .limitBreach _ => "limitBreach"
  | .failed => "failed"
  | .deadline => "deadline"
  | .responseUnconfirmed => "responseUnconfirmed"

private def snapshot (ctx : CheckState) : IO (Nat × Nat) := do
  pure (← ctx.lookups.get, ← stubRequestCount ctx)

private structure ProviderSnapshot where
  deepSeekLookups : Nat
  openAILookups : Nat
  upstreamRequests : Nat

private def snapshotProviders (ctx : CheckState) : IO ProviderSnapshot := do
  pure {
    deepSeekLookups := ← ctx.lookups.get
    openAILookups := ← ctx.openAILookups.get
    upstreamRequests := ← stubRequestCount ctx
  }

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

private def expectNoProviderProviders (ctx : CheckState) (label : String)
    (before : ProviderSnapshot) : IO Unit := do
  expectNat ctx (label ++ ".deepseek_credential_lookup_count")
    before.deepSeekLookups (← ctx.lookups.get)
  expectNat ctx (label ++ ".openai_credential_lookup_count")
    before.openAILookups (← ctx.openAILookups.get)
  expectNat ctx (label ++ ".upstream_request_count")
    before.upstreamRequests (← stubRequestCount ctx)

private def expectDispatchedOpenAI (ctx : CheckState) (label : String)
    (before : ProviderSnapshot) : IO Unit := do
  expectNat ctx (label ++ ".deepseek_credential_lookup_count")
    before.deepSeekLookups (← ctx.lookups.get)
  expectNat ctx (label ++ ".openai_credential_lookup_count")
    (before.openAILookups + 1) (← ctx.openAILookups.get)
  expectNat ctx (label ++ ".upstream_request_count")
    (before.upstreamRequests + 1) (← stubRequestCount ctx)

private def checkUpstreamRequest (ctx : CheckState) (label : String) (number : Nat)
    (fixtureBytes : ByteArray) (expectedAccept : String := "application/json")
    (expectedPath : String := "/chat/completions")
    (expectedAuthorization : String := "Bearer " ++ providerSecret) : IO Unit := do
  expectEq ctx (label ++ ".upstream_method") "POST" (← stubField ctx number "method")
  expectEq ctx (label ++ ".upstream_path") expectedPath
    (← stubField ctx number "path")
  expectEq ctx (label ++ ".upstream_host") s!"127.0.0.1:{ctx.stubPort}"
    (← stubField ctx number "host")
  expectEq ctx (label ++ ".upstream_authorization")
    expectedAuthorization (← stubField ctx number "authorization")
  expectEq ctx (label ++ ".upstream_authorization_count") "1"
    (← stubField ctx number "authorization_count")
  expectEq ctx (label ++ ".upstream_content_type") "application/json"
    (← stubField ctx number "content_type")
  expectEq ctx (label ++ ".upstream_accept") expectedAccept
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

private def makeOpenAICredentialStore (lookups : IO.Ref Nat) (storeMode : IO.Ref String) :
    Llm.Deployment.CredentialRef →
      IO (Except LlmClientLeanin.CredentialError Llm.OpenAI.Credential) :=
  fun _ => do
    lookups.modify fun n => n + 1
    let mode ← storeMode.get
    match mode with
    | "missing" => pure (.error .missing)
    | "refused" => pure (.error .refused)
    | "throw" => throw (IO.userError "synthetic OpenAI credential store failure")
    | _ =>
        match Llm.OpenAI.Credential.ofSecret openAIProviderSecret with
        | .ok credential => pure (.ok credential)
        | .error _ => pure (.error .refused)

private def expectOpenAIProviderSecretAbsent (ctx : CheckState) (label : String)
    (body : ByteArray) : IO Unit := do
  let bodyText := (String.fromUTF8? body).getD ""
  expect ctx (label ++ ".openai_provider_secret_absent")
    (!containsSubstr bodyText openAIProviderSecret)
  expect ctx (label ++ ".openai_provider_secret_detector_control")
    (containsSubstr ("Authorization: Bearer " ++ openAIProviderSecret) openAIProviderSecret)

private def mkDeployment (id model origin : String) (upstreamModel : Option String := none)
    (provider : Llm.Deployment.ProviderId := Llm.Deployment.ProviderId.deepSeek)
    (operation : Llm.Deployment.Operation := .chatCompletions) :
    Except Llm.Error.Error Llm.Deployment.Deployment := do
  let idV ← Llm.Deployment.DeploymentId.ofString id
  let originV ← Llm.Deployment.Origin.ofString origin
  let crefV ← Llm.Deployment.CredentialRef.ofString "synthetic-gateway"
  pure {
    id := idV
    provider := provider
    operation := operation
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
  let openAIChat ← mkDeployment "openai-chat-main" "gpt-synthetic-gateway"
    s!"https://127.0.0.1:{stubPort}" none Llm.Deployment.ProviderId.openAI
  let openAIRewrite ← mkDeployment "openai-rewrite-main" "gpt-synthetic-rewrite"
    s!"https://127.0.0.1:{stubPort}" (some "gpt-synthetic-other")
    Llm.Deployment.ProviderId.openAI
  let openAIResponses ← mkDeployment "openai-responses-main" "gpt-synthetic-responses"
    s!"https://127.0.0.1:{stubPort}" none Llm.Deployment.ProviderId.openAI .responses
  let openAIResponsesRewrite ← mkDeployment "openai-responses-rewrite-main"
    "gpt-synthetic-responses-rewrite" s!"https://127.0.0.1:{stubPort}"
    (some "gpt-synthetic-responses-other") Llm.Deployment.ProviderId.openAI .responses
  pure [chat, reasoner, rewrite, closed, openAIChat, openAIRewrite, openAIResponses,
    openAIResponsesRewrite]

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
  let emptyRequest := rawRequest ctx ByteArray.empty
    (defaultHeaders ctx ByteArray.empty)
  expectRefusal ctx "admission-empty-body" "success" emptyRequest 400 "empty_body"
    "invalid_request_error" none
  setScenario ctx "stream-success"
  let streamBody ← bodyFixture ctx "stream_true.json"
  let streamFixture ← bodyFixture ctx "responses/stream_success.sse"
  let streamBefore ← snapshot ctx
  let streamResponse ← sendStreamRaw ctx
    (rawRequest ctx streamBody (defaultHeaders ctx streamBody))
  assertStreamSuccess ctx "admission-stream-mode" streamResponse streamFixture
    (expectedRequestId? := some "synthetic-request-id-stream")
  expectDispatched ctx "admission-stream-mode" streamBefore
  checkUpstreamRequest ctx "admission-stream-mode" (streamBefore.2 + 1) streamBody
    "text/event-stream"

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
                  (makeCredentialStore ctx.lookups ctx.storeMode) ctx.hooks ctx.clock
                  (openAICredentialStore :=
                    makeOpenAICredentialStore ctx.openAILookups ctx.openAIStoreMode) with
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
  expectNoProvider ctx "credential-ordering" before
  let streamBody ← bodyFixture ctx "stream_true.json"
  let streamFixture ← bodyFixture ctx "responses/stream_success.sse"
  setScenario ctx "stream-success"
  let streamBefore ← snapshot ctx
  let response4 ← sendStreamRaw ctx
    (rawRequest ctx streamBody (defaultHeaders ctx streamBody))
  assertStreamSuccess ctx "credential-ordering.stream-mode" response4 streamFixture
    (expectedRequestId? := some "synthetic-request-id-stream")
  expectDispatched ctx "credential-ordering.stream-mode" streamBefore
  checkUpstreamRequest ctx "credential-ordering.stream-mode" (streamBefore.2 + 1) streamBody
    "text/event-stream"
  let successBody ← bodyFixture ctx "responses/success.json"
  let acceptedBefore ← snapshot ctx
  setScenario ctx "success"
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

private def openAILimitBody (size : Nat) : ByteArray :=
  let base :=
    "{\"model\":\"gpt-synthetic-gateway\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"limit-openai\"}]}".toUTF8
  if size <= base.size then
    base.extract 0 size
  else
    let padding := ByteArray.mk ((List.replicate (size - base.size) (32 : UInt8)).toArray)
    base ++ padding

private def sendOpenAIRequest (ctx : CheckState) (target : String) (body : ByteArray)
    (headers : List (String × String)) : IO ParsedResponse :=
  sendRaw ctx (buildRequest "POST" target "HTTP/1.1" headers body)

private def sendOpenAIValid (ctx : CheckState) (body : ByteArray) : IO ParsedResponse := do
  sendOpenAIRequest ctx openAIChatCompletionsPath body (defaultHeaders ctx body)

private def expectOpenAIRefusal (ctx : CheckState) (label scenario : String)
    (request : ByteArray) (status : Nat) (code : String) (errorType : String)
    (param : Option String) : IO Unit := do
  setScenario ctx scenario
  let before ← snapshotProviders ctx
  let response ← sendRaw ctx request
  assertError ctx label response status code errorType param
  expectNoProviderProviders ctx label before

private def scenarioOpenAIRoute (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let body ← bodyFixture ctx "openai_success_chat.json"
  let headers := defaultHeaders ctx body
  let methodRequest := buildRequest "GET" openAIChatCompletionsPath "HTTP/1.1" headers body
  expectOpenAIRefusal ctx "openai-route.method" "openai-success" methodRequest 405
    "method_not_allowed" "invalid_request_error" none
  let versionRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.0" headers body
  expectOpenAIRefusal ctx "openai-route.version" "openai-success" versionRequest 400
    "invalid_request" "invalid_request_error" (some "version")
  let queryRequest := buildRequest "POST"
    "/openai/v1/chat/completions?api-version=1" "HTTP/1.1" headers body
  expectOpenAIRefusal ctx "openai-route.target.query" "openai-success" queryRequest 404
    "route_not_found" "invalid_request_error" none
  let trailingRequest := buildRequest "POST"
    "/openai/v1/chat/completions/" "HTTP/1.1" headers body
  expectOpenAIRefusal ctx "openai-route.target.trailing" "openai-success" trailingRequest 404
    "route_not_found" "invalid_request_error" none
  let otherRequest := buildRequest "POST" "/openai/v1/other" "HTTP/1.1" headers body
  expectOpenAIRefusal ctx "openai-route.target.other_path" "openai-success" otherRequest 404
    "route_not_found" "invalid_request_error" none
  let bareRequest := buildRequest "POST" "/v1/chat/completions" "HTTP/1.1" headers body
  expectOpenAIRefusal ctx "openai-route.target.bare_path" "openai-success" bareRequest 404
    "route_not_found" "invalid_request_error" none
  let completionsRequest := buildRequest "POST"
    "/openai/v1/completions" "HTTP/1.1" headers body
  expectOpenAIRefusal ctx "openai-route.target.completions" "openai-success"
    completionsRequest 404 "route_not_found" "invalid_request_error" none
  let unknownHeaderRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (headers ++ [("X-Forwarded-For", "127.0.0.1")]) body
  expectOpenAIRefusal ctx "openai-route.headers.unknown" "openai-success"
    unknownHeaderRequest 400 "unsupported_header" "invalid_request_error" (some "x-forwarded-for")
  let duplicateTypeRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (headers ++ [("Content-Type", "application/json")]) body
  expectOpenAIRefusal ctx "openai-route.headers.duplicate_content_type" "openai-success"
    duplicateTypeRequest 400 "unsupported_header" "invalid_request_error" (some "content-type")
  let missingTypeRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (removeHeader headers "Content-Type") body
  expectOpenAIRefusal ctx "openai-route.headers.missing_content_type" "openai-success"
    missingTypeRequest 415 "unsupported_media_type" "invalid_request_error" none
  let wrongTypeRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (replaceHeader headers "Content-Type" "text/plain") body
  expectOpenAIRefusal ctx "openai-route.headers.wrong_content_type" "openai-success"
    wrongTypeRequest 415 "unsupported_media_type" "invalid_request_error" none
  setScenario ctx "openai-success"
  let successBody ← bodyFixture ctx "responses/openai_success.json"
  let charsetHeaders := replaceHeader headers "Content-Type"
    "application/json; charset=utf-8"
  let before ← snapshotProviders ctx
  let response ← sendOpenAIRequest ctx openAIChatCompletionsPath body charsetHeaders
  assertSuccess ctx "openai-route.charset" response successBody
  expectOpenAIProviderSecretAbsent ctx "openai-route.charset" response.body
  expectDispatchedOpenAI ctx "openai-route.charset" before
  checkUpstreamRequest ctx "openai-route.charset" (before.upstreamRequests + 1) body
    (expectedPath := "/v1/chat/completions")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)

private def scenarioOpenAIAuth (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let body ← bodyFixture ctx "openai_success_chat.json"
  let base := defaultHeaders ctx body
  let missingRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (removeHeader base "Authorization") body
  expectOpenAIRefusal ctx "openai-auth.missing" "openai-success" missingRequest 401
    "unauthorized" "authentication_error" none
  let malformedBody ← bodyFixture ctx "invalid_json.json"
  let malformedHeaders := defaultHeaders ctx malformedBody
  let missingInvalidBodyRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (removeHeader malformedHeaders "Authorization") malformedBody
  expectOpenAIRefusal ctx "openai-auth.missing_before_body" "openai-success"
    missingInvalidBodyRequest 401 "unauthorized" "authentication_error" none
  let duplicateRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (base ++ [("Authorization", "Bearer wrong-synthetic-token")]) body
  expectOpenAIRefusal ctx "openai-auth.duplicate" "openai-success" duplicateRequest 401
    "unauthorized" "authentication_error" none
  let malformedRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (replaceHeader base "Authorization" "Basic synthetic") body
  expectOpenAIRefusal ctx "openai-auth.malformed" "openai-success" malformedRequest 401
    "unauthorized" "authentication_error" none
  let wrongRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (replaceHeader base "Authorization" "Bearer wrong-synthetic-token") body
  expectOpenAIRefusal ctx "openai-auth.wrong" "openai-success" wrongRequest 401
    "unauthorized" "authentication_error" none
  setScenario ctx "openai-success"
  let successBody ← bodyFixture ctx "responses/openai_success.json"
  let before ← snapshotProviders ctx
  let response ← sendOpenAIValid ctx body
  assertSuccess ctx "openai-auth.accepted" response successBody
  expectOpenAIProviderSecretAbsent ctx "openai-auth.accepted" response.body
  expectDispatchedOpenAI ctx "openai-auth.accepted" before
  checkUpstreamRequest ctx "openai-auth.accepted" (before.upstreamRequests + 1) body
    (expectedPath := "/v1/chat/completions")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)

private def scenarioOpenAIAdmission (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let check (label fixture : String) (status : Nat) (code : String)
      (param : Option String := none) : IO Unit := do
    let body ← bodyFixture ctx fixture
    let request := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
      (defaultHeaders ctx body) body
    expectOpenAIRefusal ctx label "openai-success" request status code "invalid_request_error" param
  check "openai-admission.invalid_json" "invalid_json.json" 400 "invalid_json"
  check "openai-admission.non_object" "non_object_root.json" 400 "invalid_body"
  check "openai-admission.duplicate_key" "duplicate_nested_key.json" 400 "duplicate_json_key"
  check "openai-admission.escaped_duplicate" "escaped_duplicate_key.json" 400
    "duplicate_json_key"
  check "openai-admission.routing_override" "routing_override.json" 400
    "routing_override_forbidden" (some "base_url")
  check "openai-admission.privileged_mode" "privileged_mode.json" 400 "unsupported_mode"
    (some "web_search")
  let emptyRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (defaultHeaders ctx ByteArray.empty) ByteArray.empty
  expectOpenAIRefusal ctx "openai-admission.empty_body" "openai-success" emptyRequest 400
    "empty_body" "invalid_request_error" none
  setScenario ctx "openai-success"
  let limitExactBody := openAILimitBody maxBodyBytes
  let openAISuccessBody ← bodyFixture ctx "responses/openai_success.json"
  let beforeExact ← snapshotProviders ctx
  let exactResponse ← sendOpenAIValid ctx limitExactBody
  assertSuccess ctx "openai-admission.body_limit_exact" exactResponse openAISuccessBody
  expectOpenAIProviderSecretAbsent ctx "openai-admission.body_limit_exact" exactResponse.body
  expectDispatchedOpenAI ctx "openai-admission.body_limit_exact" beforeExact
  checkUpstreamRequest ctx "openai-admission.body_limit_exact"
    (beforeExact.upstreamRequests + 1) limitExactBody
    (expectedPath := "/v1/chat/completions")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
  let tooLargeBody := openAILimitBody (maxBodyBytes + 1)
  let tooLargeRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (defaultHeaders ctx tooLargeBody) tooLargeBody
  setScenario ctx "openai-success"
  let tooLargeBefore ← snapshotProviders ctx
  let tooLargeResponse ← sendRaw ctx tooLargeRequest
  expectNat ctx "openai-admission.body_limit_too_large.status" 413 tooLargeResponse.status
  expectNoProviderProviders ctx "openai-admission.body_limit_too_large" tooLargeBefore
  let streamedHeaders := removeHeader (defaultHeaders ctx ByteArray.empty) "Content-Length"
  let streamedHeaders := replaceHeader streamedHeaders "Transfer-Encoding" "chunked"
  let streamedHeadLines := ("POST " ++ openAIChatCompletionsPath ++ " HTTP/1.1") ::
    (streamedHeaders.map fun (n, v) => n ++ ": " ++ v)
  let streamedRequest := (String.intercalate "\r\n" streamedHeadLines ++ "\r\n\r\n").toUTF8
    ++ chunkedBody tooLargeBody
  setScenario ctx "openai-success"
  let streamedBefore ← snapshotProviders ctx
  let streamedResponse ← sendRaw ctx streamedRequest
  expect ctx "openai-admission.body_limit_streamed.closed_without_status"
    (streamedResponse.status == 0)
  expectNoProviderProviders ctx "openai-admission.body_limit_streamed" streamedBefore
  let payload ← bodyFixture ctx "openai_success_chat.json"
  let trailerHeaders := removeHeader (defaultHeaders ctx payload) "Content-Length"
  let trailerHeaders := replaceHeader trailerHeaders "Transfer-Encoding" "chunked"
  let trailerHeadLines := ("POST " ++ openAIChatCompletionsPath ++ " HTTP/1.1") ::
    (trailerHeaders.map fun (n, v) => n ++ ": " ++ v)
  let trailerBody := (natToHex payload.size ++ "\r\n").toUTF8 ++ payload ++ "\r\n".toUTF8
    ++ "0\r\nX-Synthetic-Trailer: inert\r\n\r\n".toUTF8
  let trailerRequest := (String.intercalate "\r\n" trailerHeadLines ++ "\r\n\r\n").toUTF8
    ++ trailerBody
  expectOpenAIRefusal ctx "openai-admission.body_trailers" "openai-success"
    trailerRequest 400 "invalid_request" "invalid_request_error" (some "trailer")

private def scenarioOpenAIDeployment (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  setScenario ctx "openai-success"
  let body ← bodyFixture ctx "openai_success_chat.json"
  let successBody ← bodyFixture ctx "responses/openai_success.json"
  let before ← snapshotProviders ctx
  let response ← sendOpenAIValid ctx body
  assertSuccess ctx "openai-deployment.accepted" response successBody
  expectOpenAIProviderSecretAbsent ctx "openai-deployment.accepted" response.body
  expectDispatchedOpenAI ctx "openai-deployment.accepted" before
  checkUpstreamRequest ctx "openai-deployment.accepted" (before.upstreamRequests + 1) body
    (expectedPath := "/v1/chat/completions")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
  let unknownBody :=
    "{\"model\":\"gpt-synthetic-unknown\",\"messages\":[{\"role\":\"user\",\"content\":\"unknown\"}]}".toUTF8
  let unknownRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (defaultHeaders ctx unknownBody) unknownBody
  expectOpenAIRefusal ctx "openai-deployment.unknown" "openai-success" unknownRequest 404
    "deployment_not_found" "invalid_request_error" none
  let rewriteBody :=
    "{\"model\":\"gpt-synthetic-rewrite\",\"messages\":[{\"role\":\"user\",\"content\":\"rewrite\"}]}".toUTF8
  let rewriteRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (defaultHeaders ctx rewriteBody) rewriteBody
  expectOpenAIRefusal ctx "openai-deployment.rewrite" "openai-success" rewriteRequest 400
    "model_rewrite_unsupported" "invalid_request_error" none

private def expectOpenAIProviderCredentialFailure (ctx : CheckState) (label mode : String) :
    IO Unit := do
  ctx.openAIStoreMode.set mode
  ctx.storeMode.set "ok"
  setScenario ctx "openai-success"
  let body ← bodyFixture ctx "openai_success_chat.json"
  let before ← snapshotProviders ctx
  let response ← sendOpenAIValid ctx body
  assertError ctx label response 500 "provider_credential_failed" "server_error" none
  expectOpenAIProviderSecretAbsent ctx label response.body
  expectNat ctx (label ++ ".deepseek_credential_lookup_count")
    before.deepSeekLookups (← ctx.lookups.get)
  expectNat ctx (label ++ ".openai_credential_lookup_count")
    (before.openAILookups + 1) (← ctx.openAILookups.get)
  expectNat ctx (label ++ ".upstream_request_count")
    before.upstreamRequests (← stubRequestCount ctx)

private def scenarioOpenAICredential (ctx : CheckState) : IO Unit := do
  expectOpenAIProviderCredentialFailure ctx "openai-credential.missing" "missing"
  expectOpenAIProviderCredentialFailure ctx "openai-credential.refused" "refused"
  expectOpenAIProviderCredentialFailure ctx "openai-credential.throws" "throw"
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  setScenario ctx "openai-success"
  let body ← bodyFixture ctx "openai_success_chat.json"
  let base := defaultHeaders ctx body
  let before ← snapshotProviders ctx
  let missingRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (removeHeader base "Authorization") body
  let response1 ← sendRaw ctx missingRequest
  assertError ctx "openai-credential.ordering.missing_auth" response1 401
    "unauthorized" "authentication_error" none
  let invalidBody ← bodyFixture ctx "invalid_json.json"
  let response2 ← sendRaw ctx (buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (defaultHeaders ctx invalidBody) invalidBody)
  assertError ctx "openai-credential.ordering.invalid_json" response2 400 "invalid_json"
    "invalid_request_error" none
  let unknownBody :=
    "{\"model\":\"gpt-synthetic-unknown\",\"messages\":[{\"role\":\"user\",\"content\":\"unknown\"}]}".toUTF8
  let response3 ← sendRaw ctx (buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
    (defaultHeaders ctx unknownBody) unknownBody)
  assertError ctx "openai-credential.ordering.unknown_deployment" response3 404
    "deployment_not_found" "invalid_request_error" none
  expectNoProviderProviders ctx "openai-credential.ordering" before
  setScenario ctx "openai-success"
  let successBody ← bodyFixture ctx "responses/openai_success.json"
  let acceptedBefore ← snapshotProviders ctx
  let accepted ← sendOpenAIValid ctx body
  assertSuccess ctx "openai-credential.accepted" accepted successBody
  expectOpenAIProviderSecretAbsent ctx "openai-credential.accepted" accepted.body
  expectDispatchedOpenAI ctx "openai-credential.accepted" acceptedBefore
  checkUpstreamRequest ctx "openai-credential.accepted"
    (acceptedBefore.upstreamRequests + 1) body
    (expectedPath := "/v1/chat/completions")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
  ctx.openAIStoreMode.set "ok"

private def scenarioOpenAIFiniteSuccess (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  setScenario ctx "openai-success"
  let body ← bodyFixture ctx "openai_success_chat.json"
  let successBody ← bodyFixture ctx "responses/openai_success.json"
  let before ← snapshotProviders ctx
  let response ← sendOpenAIValid ctx body
  assertSuccess ctx "openai-finite-success" response successBody
  expectOpenAIProviderSecretAbsent ctx "openai-finite-success" response.body
  expectDispatchedOpenAI ctx "openai-finite-success" before
  checkUpstreamRequest ctx "openai-finite-success" (before.upstreamRequests + 1) body
    (expectedPath := "/v1/chat/completions")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)

private def scenarioOpenAIUpstreamErrorWithHeaders (ctx : CheckState) (label scenario : String)
    (expectedStatus : Nat) (expectedCode expectedType : String)
    (expectedRequestId? expectedRetry? : Option String) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  setScenario ctx scenario
  let body ← bodyFixture ctx "openai_success_chat.json"
  let before ← snapshotProviders ctx
  let response ← sendOpenAIValid ctx body
  assertError ctx label response expectedStatus expectedCode expectedType none
  expectOpenAIProviderSecretAbsent ctx label response.body
  expectDispatchedOpenAI ctx label before
  checkUpstreamRequest ctx label (before.upstreamRequests + 1) body
    (expectedPath := "/v1/chat/completions")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
  match expectedRequestId? with
  | some value => expectHeader ctx label response "X-Request-Id" value
  | none => expectHeaderAbsent ctx label response "X-Request-Id"
  match expectedRetry? with
  | some value => expectHeader ctx label response "Retry-After" value
  | none => expectHeaderAbsent ctx label response "Retry-After"
  let responseText := (String.fromUTF8? response.body).getD ""
  let providerErrorText ← readFixtureText ctx "responses/openai_provider_error.json"
  expect ctx (label ++ ".provider_marker_detector_control")
    (containsSubstr providerErrorText "provider-secret-marker")
  expect ctx (label ++ ".provider_marker_absent")
    (!containsSubstr responseText "provider-secret-marker")
  expect ctx (label ++ ".provider_url_absent")
    (!containsSubstr responseText "provider.invalid")
  expect ctx (label ++ ".provider_account_absent")
    (!containsSubstr responseText "account-9876")

private def scenarioOpenAIUpstreamError (ctx : CheckState) (label scenario : String)
    (expectedStatus : Nat) (expectedCode expectedType : String) : IO Unit :=
  scenarioOpenAIUpstreamErrorWithHeaders ctx label scenario expectedStatus expectedCode
    expectedType none none

private def scenarioOpenAIUpstreamMalformed (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  setScenario ctx "openai-malformed"
  let body ← bodyFixture ctx "openai_success_chat.json"
  let before ← snapshotProviders ctx
  let response ← sendOpenAIValid ctx body
  assertError ctx "openai-upstream-malformed" response 502 "upstream_failed"
    "server_error" none
  expectOpenAIProviderSecretAbsent ctx "openai-upstream-malformed" response.body
  expectDispatchedOpenAI ctx "openai-upstream-malformed" before
  let responseText := (String.fromUTF8? response.body).getD ""
  let malformedText ← readFixtureText ctx "responses/malformed.json"
  expect ctx "openai-upstream-malformed.marker_detector_control"
    (containsSubstr malformedText "not-valid-json-provider-marker")
  expect ctx "openai-upstream-malformed.marker_absent"
    (!containsSubstr responseText "not-valid-json-provider-marker")
  expectHeaderAbsent ctx "openai-upstream-malformed" response "Retry-After"
  expectHeaderAbsent ctx "openai-upstream-malformed" response "X-Request-Id"

private structure ConfigArgs where
  readDeadlineMs : Nat := 30000
  exchangeDeadlineMs : Nat := 1500
  maxInFlight : Nat := 1
  maxResponseBytes : Nat := maxResponseBytes
  handoffDeadlineMs : Nat := 5000
  maxPendingHandoffs : Nat := 4
  streamLimits : Llm.Limits.StreamLimits := {}
  clock : Option LeanIn.Runtime.Clock := none
  onExchange : Option Delivery.ExchangeObserver := none

private def makeConfigWith (ctx : CheckState) (args : ConfigArgs) :
    IO GatewayConfig := do
  let clock := args.clock.getD ctx.clock
  let onExchange :=
    args.onExchange.getD (fun record => ctx.records.modify fun records => records.push record)
  match StaticBearer.ofString bearerSecret with
  | .error error => throw (IO.userError s!"static bearer refused: {reprStr error}")
  | .ok bearer =>
      match buildDeployments ctx.stubPort with
      | .error error => throw (IO.userError s!"deployment build failed: {reprStr error}")
      | .ok deployments =>
          match GatewayConfig.create deployments bearer
              (makeCredentialStore ctx.lookups ctx.storeMode) ctx.hooks clock
              (requestLimits := { maxBodyBytes := maxBodyBytes })
              (maxResponseBytes := args.maxResponseBytes)
              (maxInFlight := args.maxInFlight)
              (exchangeDeadlineMs := args.exchangeDeadlineMs)
              (readDeadlineMs := args.readDeadlineMs)
              (caFile := some ctx.caFile)
              (handoffDeadlineMs := args.handoffDeadlineMs)
              (maxPendingHandoffs := args.maxPendingHandoffs)
              (streamLimits := args.streamLimits)
              (onExchange := onExchange)
              (openAICredentialStore :=
                makeOpenAICredentialStore ctx.openAILookups ctx.openAIStoreMode) with
          | .ok config => pure config
          | .error error => throw (IO.userError s!"gateway config refused: {reprStr error}")

private def makeConfig (ctx : CheckState) (readDeadline : Nat := 30000) :
    IO GatewayConfig :=
  makeConfigWith ctx { readDeadlineMs := readDeadline }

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

private def withRoute (ctx : CheckState) (args : ConfigArgs) (action : Nat → IO Unit) :
    IO Unit := do
  let config ← makeConfigWith ctx args
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  action port
  let stopped ← try
      server.stop
    catch error =>
      recordFailure ctx s!"route_stop: {error}"
      pure (.ok ())
  match stopped with
  | .ok () => pure ()
  | .error error => recordFailure ctx s!"route_outcome: {error}"

private def scenarioStreamParity (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  setScenario ctx "success"
  let finiteBody ← bodyFixture ctx "success_chat.json"
  let finiteFixture ← bodyFixture ctx "responses/success.json"
  let finiteBefore ← snapshot ctx
  let finiteResponse ← sendRaw ctx
    (rawRequest ctx finiteBody (defaultHeaders ctx finiteBody))
  assertSuccess ctx "stream-parity.finite" finiteResponse finiteFixture
  expectDispatched ctx "stream-parity.finite" finiteBefore
  checkUpstreamRequest ctx "stream-parity.finite" (finiteBefore.2 + 1) finiteBody
  setScenario ctx "stream-success"
  let streamBody ← bodyFixture ctx "stream_true.json"
  let streamFixture ← bodyFixture ctx "responses/stream_success.sse"
  let before ← snapshot ctx
  let response ← sendStreamRaw ctx
    (rawRequest ctx streamBody (defaultHeaders ctx streamBody))
  assertStreamSuccess ctx "stream-parity.stream" response streamFixture
    (expectedRequestId? := some "synthetic-request-id-stream")
  expectDispatched ctx "stream-parity.stream" before
  checkUpstreamRequest ctx "stream-parity.stream" (before.2 + 1) streamBody
    "text/event-stream"
  let syntheticChunked :=
    ("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ++
      "Transfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n").toUTF8
  let chunkedControl := parseStreamResponse syntheticChunked
  expect ctx "stream-parity.terminal_chunk_detector_control" chunkedControl.terminalChunk
  expect ctx "stream-parity.chunked_body_detector_control"
    (chunkedControl.decoded == "hello".toUTF8)
  let headOnly :=
    ("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ++
      "Transfer-Encoding: chunked\r\n\r\n").toUTF8
  expect ctx "stream-parity.terminal_chunk_detector_negative_control"
    (!(parseStreamResponse headOnly).terminalChunk)

private def scenarioStreamToolFragments (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  setScenario ctx "stream-tool-fragments"
  let body ← bodyFixture ctx "stream_true.json"
  let fixture ← bodyFixture ctx "responses/stream_tool_fragments.sse"
  let before ← snapshot ctx
  let beforeRecords ← ctx.records.get
  let response ← sendStreamRaw ctx
    (rawRequest ctx body (defaultHeaders ctx body))
  assertStreamSuccess ctx "stream-tool-fragments" response fixture
  expectDispatched ctx "stream-tool-fragments" before
  checkUpstreamRequest ctx "stream-tool-fragments" (before.2 + 1) body
    "text/event-stream"
  let observed ← waitForCondition
    (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 1000
  expect ctx "stream-tool-fragments.record_observed" observed
  let after ← ctx.records.get
  expectNat ctx "stream-tool-fragments.record_count_delta" 1
    (after.size - beforeRecords.size)
  if after.size > beforeRecords.size then
    match after.toList.reverse with
    | record :: _ =>
        expect ctx "stream-tool-fragments.record_success"
          (record.observation.outcome == .success)
        expect ctx "stream-tool-fragments.record_upstream_completed"
          record.upstreamCompleted
        expect ctx "stream-tool-fragments.record_delivery_delivered"
          (record.delivery == .delivered)
        expectNat ctx "stream-tool-fragments.sse_events" 4
          record.observation.sseEvents
        expect ctx "stream-tool-fragments.usage_complete"
          (record.observation.usage.availability == .complete)
        expect ctx "stream-tool-fragments.usage_input_known"
          (record.observation.usage.input == .known 9)
        expect ctx "stream-tool-fragments.usage_output_known"
          (record.observation.usage.output == .known 4)
        expect ctx "stream-tool-fragments.usage_total_known"
          (record.observation.usage.totalReported == .known 13)
        expect ctx "stream-tool-fragments.terminal_chunk_positive"
          (containsSubstr ((String.fromUTF8? fixture).getD "") "[DONE]")
    | [] => recordFailure ctx "stream-tool-fragments.record_missing"
  else
    recordFailure ctx "stream-tool-fragments.record_missing"

private def scenarioStreamPrecommitErrors (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let streamBody ← bodyFixture ctx "stream_true.json"
  let statusCases : List (String × String × Nat × String × String) := [
    ("stream-precommit.status-400", "status-400", 400, "synthetic_provider_code",
      "invalid_request_error"),
    ("stream-precommit.status-422", "status-422", 422, "synthetic_provider_code",
      "invalid_request_error"),
    ("stream-precommit.status-422-type-only", "status-422-type-only", 422,
      "synthetic_provider_type", "invalid_request_error"),
    ("stream-precommit.status-400-unsafe-code", "status-400-unsafe-code", 400,
      "upstream_error", "invalid_request_error"),
    ("stream-precommit.status-429", "status-429", 429, "synthetic_provider_code",
      "invalid_request_error"),
    ("stream-precommit.status-500", "status-500", 500, "synthetic_provider_code",
      "server_error"),
    ("stream-precommit.status-500-long-code", "status-500-long-code", 500,
      "upstream_error", "server_error"),
    ("stream-precommit.status-503", "status-503", 503, "synthetic_provider_code",
      "server_error"),
    ("stream-precommit.status-401", "status-401", 502, "upstream_credential_failed",
      "server_error"),
    ("stream-precommit.status-403", "status-403", 502, "upstream_credential_failed",
      "server_error")
  ]
  for (label, scenario, status, code, errorType) in statusCases do
    setScenario ctx scenario
    let before ← snapshot ctx
    let response ← sendRaw ctx
      (rawRequest ctx streamBody (defaultHeaders ctx streamBody))
    assertStreamError ctx label response status code errorType none
    expectDispatched ctx label before
    checkUpstreamRequest ctx label (before.2 + 1) streamBody "text/event-stream"
  setScenario ctx "status-429-retry"
  let retryBefore ← snapshot ctx
  let retryResponse ← sendRaw ctx
    (rawRequest ctx streamBody (defaultHeaders ctx streamBody))
  assertError ctx "stream-precommit.status-429-retry" retryResponse 429
    "synthetic_provider_code" "invalid_request_error" none
  expectNat ctx "stream-precommit.status-429-retry.transfer_encoding_absent_count" 0
    (headerValues retryResponse "Transfer-Encoding").length
  expectHeader ctx "stream-precommit.status-429-retry" retryResponse "X-Request-Id"
    "synthetic-request-id-429"
  expectHeader ctx "stream-precommit.status-429-retry" retryResponse "Retry-After" "120"
  expectDispatched ctx "stream-precommit.status-429-retry" retryBefore
  setScenario ctx "status-500-retry"
  let retry500Before ← snapshot ctx
  let retry500Response ← sendRaw ctx
    (rawRequest ctx streamBody (defaultHeaders ctx streamBody))
  assertStreamError ctx "stream-precommit.status-500-retry" retry500Response 500
    "synthetic_provider_code" "server_error" none
  expectDispatched ctx "stream-precommit.status-500-retry" retry500Before
  for (label, scenario) in [
      ("stream-precommit.non-sse-200", "stream-non-sse-error"),
      ("stream-precommit.malformed-head", "stream-malformed-head")] do
    setScenario ctx scenario
    let before ← snapshot ctx
    let response ← sendRaw ctx
      (rawRequest ctx streamBody (defaultHeaders ctx streamBody))
    assertStreamError ctx label response 502 "upstream_failed" "server_error" none
    expectDispatched ctx label before
    checkUpstreamRequest ctx label (before.2 + 1) streamBody "text/event-stream"
  withRoute ctx { exchangeDeadlineMs := 250 } fun port => do
    setScenario ctx "stream-slow-head"
    let before ← snapshot ctx
    let request := rawRequestAtPort ctx port streamBody
    let response ← match ← tcpExchangeRawBounded port request 3000 with
      | some (.ok bytes) => pure (parseResponse bytes)
      | some (.error detail) =>
          recordFailure ctx s!"stream-precommit.slow-head.transport: {detail}"
          pure {}
      | none =>
          recordFailure ctx "stream-precommit.slow-head.settle_timeout"
          pure {}
    assertStreamError ctx "stream-precommit.slow-head" response 504
      "upstream_deadline_exceeded" "server_error" none
    expectDispatched ctx "stream-precommit.slow-head" before
  for mode in ["missing", "refused", "throw"] do
    ctx.storeMode.set mode
    setScenario ctx "stream-success"
    let before ← snapshot ctx
    let response ← sendRaw ctx
      (rawRequest ctx streamBody (defaultHeaders ctx streamBody))
    let label := "stream-precommit.credential-" ++ mode
    assertStreamError ctx label response 500 "provider_credential_failed" "server_error" none
    expectNat ctx (label ++ ".credential_lookup_count") (before.1 + 1)
      (← ctx.lookups.get)
    expectNat ctx (label ++ ".upstream_request_count") before.2
      (← stubRequestCount ctx)
  ctx.storeMode.set "ok"
  let unknownBody :=
    "{\"model\":\"deepseek-unknown\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"unknown stream\"}]}".toUTF8
  setScenario ctx "success"
  let unknownBefore ← snapshot ctx
  let unknownResponse ← sendRaw ctx
    (rawRequest ctx unknownBody (defaultHeaders ctx unknownBody))
  assertStreamError ctx "stream-precommit.unknown-deployment" unknownResponse 404
    "deployment_not_found" "invalid_request_error" none
  expectNoProvider ctx "stream-precommit.unknown-deployment" unknownBefore

private def scenarioStreamSiblingIsolation (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let peerPath := ctx.fixturesDir ++ "/../stream-peer.bun.js"
  for name in ["sibling-a-request", "sibling-a-head-release", "sibling-b-release",
      "sibling-b-first-chunk-sent", "peer-b-first-chunk", "peer-a-reset",
      "peer-b-capture"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  let config ← makeConfigWith ctx {
    exchangeDeadlineMs := 5000
    maxInFlight := 2
    handoffDeadlineMs := 150
    maxPendingHandoffs := 4
    onExchange := some (fun record => records.modify fun current => current.push record) }
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  setScenario ctx "stream-sibling"
  let chatBody ← bodyFixture ctx "stream_true.json"
  let reasonerBody ← bodyFixture ctx "stream_true_reasoner.json"
  let streamFixture ← bodyFixture ctx "responses/stream_success.sse"
  let before ← snapshot ctx
  let child ← IO.Process.spawn
    { cmd := "bun"
      args := #[peerPath, "sibling", toString port, ctx.fixturesDir, ctx.syncDir]
      stdout := .inherit
      stderr := .inherit }
  let firstObserved ← waitForPath (ctx.syncDir ++ "/peer-b-first-chunk") 600
  expect ctx "stream-sibling.b_first_chunk_observed" firstObserved
  expectNat ctx "stream-sibling.records_before_a_reset" 0 (← records.get).size
  let resetObserved ← waitForPath (ctx.syncDir ++ "/peer-a-reset") 600
  expect ctx "stream-sibling.a_reset_observed" resetObserved
  let aReaped ← waitForCondition (do
      let current ← records.get
      pure (current.any fun record =>
        record.observation.requestedModel == "deepseek-reasoner")) 600
  expect ctx "stream-sibling.a_reaped" aReaped
  let recordsAfterA ← records.get
  expectNat ctx "stream-sibling.record_count_after_a" 1 recordsAfterA.size
  match recordsAfterA.toList with
  | aRecord :: _ =>
      expect ctx "stream-sibling.a_delivery_notRun" (aRecord.delivery == .notRun)
      expect ctx "stream-sibling.a_upstream_not_completed" (!aRecord.upstreamCompleted)
      expect ctx "stream-sibling.a_observation_cancelled"
        (aRecord.observation.outcome == .cancelled)
      expect ctx "stream-sibling.a_model_reasoner"
        (aRecord.observation.requestedModel == "deepseek-reasoner")
      emit "stream_sibling_a_record"
        (deliveryOutcomeText aRecord.delivery ++ ":" ++
          observationOutcomeText aRecord.observation.outcome)
  | [] => recordFailure ctx "stream-sibling.a_record_missing"
  expect ctx "stream-sibling.b_not_reaped_before_release"
    (!(recordsAfterA.any fun record =>
      record.observation.requestedModel == "deepseek-chat"))
  expectNat ctx "stream-sibling.stub_requests_after_a" (before.2 + 2)
    (← stubRequestCount ctx)
  setScenario ctx "stream-success"
  let cResponse ← sendStreamRawAtPort ctx port
    (rawRequestAtPort ctx port chatBody)
  assertStreamSuccess ctx "stream-sibling.c" cResponse streamFixture
    (expectedRequestId? := some "synthetic-request-id-stream")
  let cRecorded ← waitForCondition (do pure ((← records.get).size >= 2)) 200
  expect ctx "stream-sibling.c_recorded" cRecorded
  let recordsAfterC ← records.get
  expectNat ctx "stream-sibling.record_count_after_c" 2 recordsAfterC.size
  expect ctx "stream-sibling.b_still_not_reaped"
    (!(recordsAfterC.any fun record =>
      record.observation.requestedModel == "deepseek-chat" &&
        record.delivery != .delivered))
  IO.FS.writeFile (ctx.syncDir ++ "/sibling-b-release") "release\n"
  let peerExit ← child.wait
  expect ctx "stream-sibling.peer_exit_zero" (peerExit == 0)
  let captureRead ← try
      pure (some (← IO.FS.readBinFile (ctx.syncDir ++ "/peer-b-capture")))
    catch _ => pure none
  match captureRead with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "stream_sibling_b_status" (toString parsed.status)
      emit "stream_sibling_b_terminal_chunk" (toString parsed.terminalChunk)
      emit "stream_sibling_b_decoded_size" (toString parsed.decoded.size)
      assertStreamSuccess ctx "stream-sibling.b" parsed streamFixture
        (expectedRequestId? := some "synthetic-request-id-sibling")
  | none => recordFailure ctx "stream-sibling.b_capture_missing"
  let bRecorded ← waitForCondition (do pure ((← records.get).size >= 3)) 400
  expect ctx "stream-sibling.b_recorded" bRecorded
  let finalRecords ← records.get
  expectNat ctx "stream-sibling.record_count_after_b" 3 finalRecords.size
  let chatRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-chat"
  let reasonerRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-reasoner"
  expectNat ctx "stream-sibling.chat_record_count" 2 chatRecords.size
  expectNat ctx "stream-sibling.reasoner_record_count" 1 reasonerRecords.size
  expect ctx "stream-sibling.chat_records_delivered"
    (chatRecords.all fun record =>
      record.upstreamCompleted && record.delivery == .delivered)
  expect ctx "stream-sibling.usage_retained"
    (chatRecords.all fun record =>
      record.observation.usage.availability == .complete &&
        record.observation.usage.input == .known 11 &&
        record.observation.usage.output == .known 7)
  let ids := finalRecords.toList.map fun record => record.exchangeId
  expect ctx "stream-sibling.distinct_exchange_ids"
    (ids.eraseDups.length == ids.length)
  setScenario ctx "stream-success"
  let dResponse ← sendStreamRawAtPort ctx port
    (rawRequestAtPort ctx port chatBody)
  assertStreamSuccess ctx "stream-sibling.d" dResponse streamFixture
    (expectedRequestId? := some "synthetic-request-id-stream")
  let dRecorded ← waitForCondition (do pure ((← records.get).size >= 4)) 200
  expect ctx "stream-sibling.d_recorded" dRecorded
  let finalAfterD ← records.get
  expectNat ctx "stream-sibling.final_record_count" 4 finalAfterD.size
  let finalChatRecords := finalAfterD.filter fun record =>
    record.observation.requestedModel == "deepseek-chat"
  let finalReasonerRecords := finalAfterD.filter fun record =>
    record.observation.requestedModel == "deepseek-reasoner"
  expectNat ctx "stream-sibling.final_chat_record_count" 3 finalChatRecords.size
  expectNat ctx "stream-sibling.final_reasoner_record_count" 1 finalReasonerRecords.size
  expect ctx "stream-sibling.final_chat_records_delivered"
    (finalChatRecords.all fun record =>
      record.upstreamCompleted && record.delivery == .delivered)
  expect ctx "stream-sibling.final_usage_retained"
    (finalChatRecords.all fun record =>
      record.observation.usage.availability == .complete &&
        record.observation.usage.input == .known 11 &&
        record.observation.usage.output == .known 7)
  let finalAfterDIds := finalAfterD.toList.map fun record => record.exchangeId
  expect ctx "stream-sibling.final_distinct_exchange_ids"
    (finalAfterDIds.eraseDups.length == finalAfterDIds.length)
  expectNat ctx "stream-sibling.credential_lookups" (before.1 + 4)
    (← ctx.lookups.get)
  expectNat ctx "stream-sibling.upstream_requests" (before.2 + 4)
    (← stubRequestCount ctx)
  checkUpstreamRequest ctx "stream-sibling.b_request" (before.2 + 1) chatBody
    "text/event-stream"
  checkUpstreamRequest ctx "stream-sibling.a_request" (before.2 + 2) reasonerBody
    "text/event-stream"
  checkUpstreamRequest ctx "stream-sibling.c_request" (before.2 + 3) chatBody
    "text/event-stream"
  checkUpstreamRequest ctx "stream-sibling.d_request" (before.2 + 4) chatBody
    "text/event-stream"
  let stopped ← try
      server.stop
    catch error =>
      recordFailure ctx s!"stream-sibling.server_stop: {error}"
      pure (.ok ())
  match stopped with
  | .ok () => pure ()
  | .error error => recordFailure ctx s!"stream-sibling.server_outcome: {error}"

private structure LaneObservation where
  serverCount : Nat
  serverTids : List UInt64
  runnerCount : Nat
  runnerTids : List UInt64
  inFlight : Nat
  active : Nat

private def observeLane (server : Route.GatewayServer) : IO LaneObservation := do
  let serverTids ← Route.GatewayServer.serverCarrierTids server
  let runnerTids ← Exchange.Runner.carrierTids server.runner
  let inFlight ← Exchange.Runner.inFlightCount server.runner
  let active ← Exchange.Runner.activeExchangeCount server.runner
  pure {
    serverCount := Route.GatewayServer.serverCarrierCount server
    serverTids := serverTids
    runnerCount := Exchange.Runner.carrierCount server.runner
    runnerTids := runnerTids
    inFlight := inFlight
    active := active
  }

private def sameTidSet (left right : List UInt64) : Bool :=
  left.length == right.length &&
    left.all (fun tid => right.contains tid) &&
    right.all (fun tid => left.contains tid)

private def checkLaneOwnership (ctx : CheckState) (label : String)
    (obs : LaneObservation) : IO Unit := do
  expectNat ctx (label ++ ".server_carrier_count") 2 obs.serverCount
  expectNat ctx (label ++ ".server_carrier_tid_count") 2 obs.serverTids.length
  expect ctx (label ++ ".server_carrier_tids_nonzero")
    (obs.serverTids.all fun tid => tid != 0)
  expect ctx (label ++ ".server_carrier_tids_distinct")
    (obs.serverTids.eraseDups.length == obs.serverTids.length)
  expectNat ctx (label ++ ".runner_carrier_count") 1 obs.runnerCount
  expectNat ctx (label ++ ".runner_carrier_tid_count") 1 obs.runnerTids.length
  expect ctx (label ++ ".runner_carrier_tid_nonzero")
    (obs.runnerTids.all fun tid => tid != 0)
  expect ctx (label ++ ".runner_tids_disjoint_from_server")
    (obs.runnerTids.all fun tid => !(obs.serverTids.contains tid))

private def expectLaneCounts (ctx : CheckState) (label : String) (expected maxInFlight : Nat)
    (obs : LaneObservation) : IO Unit := do
  expectNat ctx (label ++ ".in_flight_count") expected obs.inFlight
  expectNat ctx (label ++ ".active_exchange_count") expected obs.active
  expect ctx (label ++ ".within_max_in_flight")
    (obs.inFlight <= maxInFlight && obs.active <= maxInFlight)

private def expectLaneCarrierStability (ctx : CheckState) (label : String)
    (base later : LaneObservation) : IO Unit := do
  expect ctx (label ++ ".server_carrier_set_identical")
    (sameTidSet base.serverTids later.serverTids)
  expect ctx (label ++ ".server_carrier_count_identical")
    (base.serverCount == later.serverCount)
  expect ctx (label ++ ".runner_carrier_count_identical")
    (base.runnerCount == later.runnerCount)
  expect ctx (label ++ ".runner_carrier_tids_identical")
    (base.runnerTids == later.runnerTids)

private def scenarioLaneCapacityOwnership (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  for name in ["lane-a-request", "lane-b-request", "lane-b-first-chunk-sent",
      "lane-a-release", "lane-b-release"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  let config ← makeConfigWith ctx {
    maxInFlight := 2
    exchangeDeadlineMs := 10000
    onExchange := some (fun record => records.modify fun current => current.push record) }
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  let chatBody ← bodyFixture ctx "stream_true.json"
  let reasonerBody ← bodyFixture ctx "stream_true_reasoner.json"
  let streamFixture ← bodyFixture ctx "responses/stream_success.sse"
  let before ← snapshot ctx
  let obsBefore ← observeLane server
  checkLaneOwnership ctx "lane-capacity.before" obsBefore
  expectLaneCounts ctx "lane-capacity.before" 0 2 obsBefore
  setScenario ctx "stream-lane-capacity"
  let aTask ← IO.asTask (tcpExchangeRaw port
      (rawRequestAtPort ctx port reasonerBody)) _root_.Task.Priority.dedicated
  let bTask ← IO.asTask (tcpExchangeRaw port
      (rawRequestAtPort ctx port chatBody)) _root_.Task.Priority.dedicated
  let bothDispatched ← waitForRequestCount ctx (before.2 + 2) 2000
  expect ctx "lane-capacity.both_upstream_requests_recorded" bothDispatched
  let bChunkSent ← waitForPath (ctx.syncDir ++ "/lane-b-first-chunk-sent") 600
  expect ctx "lane-capacity.b_first_chunk_sent" bChunkSent
  let obsDuring ← observeLane server
  checkLaneOwnership ctx "lane-capacity.during" obsDuring
  expectLaneCounts ctx "lane-capacity.during" 2 2 obsDuring
  expectLaneCarrierStability ctx "lane-capacity.before_during" obsBefore obsDuring
  let thirdResponse ← match ← tcpExchangeRawBounded port
      (rawRequestAtPort ctx port chatBody) 3000 with
    | some (.ok bytes) => pure (parseResponse bytes)
    | some (.error detail) =>
        recordFailure ctx s!"lane-capacity.third_capacity_refusal.transport: {detail}"
        pure {}
    | none =>
        recordFailure ctx "lane-capacity.third_capacity_refusal.settle_timeout"
        pure {}
  assertError ctx "lane-capacity.third_capacity_refusal" thirdResponse 502
    "upstream_failed" "server_error" none
  expectNat ctx "lane-capacity.third_lookup_count" (before.1 + 2)
    (← ctx.lookups.get)
  expectNat ctx "lane-capacity.third_upstream_request_count" (before.2 + 2)
    (← stubRequestCount ctx)
  expectNat ctx "lane-capacity.third_no_record" 0 (← records.get).size
  IO.FS.writeFile (ctx.syncDir ++ "/lane-b-release") "release\n"
  let bRecorded ← waitForCondition (do pure ((← records.get).size >= 1)) 600
  expect ctx "lane-capacity.b_recorded" bRecorded
  let bResponse ← match ← IO.wait bTask with
    | .ok (.ok bytes) => pure (some (parseStreamResponse bytes))
    | .ok (.error detail) =>
        recordFailure ctx s!"lane-capacity.b.transport: {detail}"
        pure none
    | .error error =>
        recordFailure ctx s!"lane-capacity.b.task: {error}"
        pure none
  match bResponse with
  | some parsed =>
      assertStreamSuccess ctx "lane-capacity.b" parsed streamFixture
        (expectedRequestId? := some "synthetic-request-id-lane-b")
  | none => pure ()
  let obsAfterB ← observeLane server
  checkLaneOwnership ctx "lane-capacity.after_b" obsAfterB
  expectLaneCounts ctx "lane-capacity.after_b" 1 2 obsAfterB
  expectLaneCarrierStability ctx "lane-capacity.before_after_b" obsBefore obsAfterB
  IO.FS.writeFile (ctx.syncDir ++ "/lane-a-release") "release\n"
  let aRecorded ← waitForCondition (do pure ((← records.get).size >= 2)) 600
  expect ctx "lane-capacity.a_recorded" aRecorded
  let aResponse ← match ← IO.wait aTask with
    | .ok (.ok bytes) => pure (some (parseStreamResponse bytes))
    | .ok (.error detail) =>
        recordFailure ctx s!"lane-capacity.a.transport: {detail}"
        pure none
    | .error error =>
        recordFailure ctx s!"lane-capacity.a.task: {error}"
        pure none
  match aResponse with
  | some parsed =>
      assertStreamSuccess ctx "lane-capacity.a" parsed streamFixture
        (expectedRequestId? := some "synthetic-request-id-lane-a")
  | none => pure ()
  let obsAfterBoth ← observeLane server
  checkLaneOwnership ctx "lane-capacity.after_both" obsAfterBoth
  expectLaneCounts ctx "lane-capacity.after_both" 0 2 obsAfterBoth
  expectLaneCarrierStability ctx "lane-capacity.before_after_both" obsBefore obsAfterBoth
  let settledRecords ← records.get
  expectNat ctx "lane-capacity.records_after_both" 2 settledRecords.size
  let bRecord? := settledRecords.find? fun record =>
    record.observation.requestedModel == "deepseek-chat"
  let aRecord? := settledRecords.find? fun record =>
    record.observation.requestedModel == "deepseek-reasoner"
  match aRecord?, bRecord? with
  | some aRecord, some bRecord =>
      expect ctx "lane-capacity.a_record_success"
        (aRecord.observation.outcome == .success && aRecord.upstreamCompleted &&
          aRecord.delivery == .delivered)
      expect ctx "lane-capacity.b_record_success"
        (bRecord.observation.outcome == .success && bRecord.upstreamCompleted &&
          bRecord.delivery == .delivered)
      expect ctx "lane-capacity.ab_usage_retained"
        (aRecord.observation.usage.availability == .complete &&
          aRecord.observation.usage.input == .known 11 &&
          aRecord.observation.usage.output == .known 7 &&
          aRecord.observation.usage.totalReported == .known 18 &&
          bRecord.observation.usage.availability == .complete &&
          bRecord.observation.usage.input == .known 11 &&
          bRecord.observation.usage.output == .known 7 &&
          bRecord.observation.usage.totalReported == .known 18)
      expect ctx "lane-capacity.ab_distinct_exchange_ids"
        (aRecord.exchangeId != bRecord.exchangeId)
  | _, _ => recordFailure ctx "lane-capacity.ab_records_missing"
  setScenario ctx "stream-success"
  let cResponse ← sendStreamRawAtPort ctx port
    (rawRequestAtPort ctx port chatBody)
  assertStreamSuccess ctx "lane-capacity.c" cResponse streamFixture
    (expectedRequestId? := some "synthetic-request-id-stream")
  let cRecorded ← waitForCondition (do pure ((← records.get).size >= 3)) 200
  expect ctx "lane-capacity.c_recorded" cRecorded
  let obsAfterC ← observeLane server
  checkLaneOwnership ctx "lane-capacity.after_c" obsAfterC
  expectLaneCounts ctx "lane-capacity.after_c" 0 2 obsAfterC
  expectLaneCarrierStability ctx "lane-capacity.before_after_c" obsBefore obsAfterC
  IO.sleep 120
  let finalRecords ← records.get
  expectNat ctx "lane-capacity.final_record_count" 3 finalRecords.size
  let finalIds := finalRecords.toList.map fun record => record.exchangeId
  expect ctx "lane-capacity.final_distinct_exchange_ids"
    (finalIds.eraseDups.length == finalIds.length)
  let chatRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-chat"
  let reasonerRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-reasoner"
  expectNat ctx "lane-capacity.chat_record_count" 2 chatRecords.size
  expectNat ctx "lane-capacity.reasoner_record_count" 1 reasonerRecords.size
  expect ctx "lane-capacity.all_records_delivered_success"
    (finalRecords.all fun record =>
      record.observation.outcome == .success && record.upstreamCompleted &&
        record.delivery == .delivered &&
        record.observation.usage.availability == .complete &&
        record.observation.usage.input == .known 11 &&
        record.observation.usage.output == .known 7 &&
        record.observation.usage.totalReported == .known 18)
  expectNat ctx "lane-capacity.credential_lookups" (before.1 + 3)
    (← ctx.lookups.get)
  expectNat ctx "lane-capacity.upstream_requests" (before.2 + 3)
    (← stubRequestCount ctx)
  let firstBody ← requestBody ctx (before.2 + 1)
  let secondBody ← requestBody ctx (before.2 + 2)
  let matchedAB :=
    (firstBody == some reasonerBody && secondBody == some chatBody) ||
      (firstBody == some chatBody && secondBody == some reasonerBody)
  expect ctx "lane-capacity.upstream_request_pair_shape" matchedAB
  if matchedAB then
    let (aNumber, bNumber) :=
      if firstBody == some reasonerBody then (before.2 + 1, before.2 + 2)
      else (before.2 + 2, before.2 + 1)
    checkUpstreamRequest ctx "lane-capacity.a_request" aNumber reasonerBody
      "text/event-stream"
    checkUpstreamRequest ctx "lane-capacity.b_request" bNumber chatBody
      "text/event-stream"
  checkUpstreamRequest ctx "lane-capacity.c_request" (before.2 + 3) chatBody
    "text/event-stream"
  let stopped ← try
      server.stop
    catch error =>
      recordFailure ctx s!"lane-capacity.server_stop: {error}"
      pure (.ok ())
  match stopped with
  | .ok () => pure ()
  | .error error => recordFailure ctx s!"lane-capacity.server_outcome: {error}"

private def capacityDetectorLabel (hasTerminalRecord upstreamPeerClosed : Bool) : String :=
  if !hasTerminalRecord && !upstreamPeerClosed then "backpressured"
  else if hasTerminalRecord && upstreamPeerClosed then "closed"
  else "inconsistent"

private def readPeerCapture (path : String) : IO (Option ByteArray) := do
  try
    if ← System.FilePath.pathExists path then
      pure (some (← IO.FS.readBinFile path))
    else
      pure none
  catch _ => pure none

private def stallScenarioConfig (ctx : CheckState)
    (records : IO.Ref (Array Delivery.GatewayExchangeRecord)) : IO GatewayConfig :=
  makeConfigWith ctx {
    maxInFlight := 2
    exchangeDeadlineMs := 30000
    maxResponseBytes := 65536 * 1024
    handoffDeadlineMs := 5000
    maxPendingHandoffs := 4
    streamLimits := { maxPendingEventBytes := 1024 * 1024, maxResponseBytes := none }
    onExchange := some (fun record => records.modify fun current => current.push record) }

private def checkStallControlExchange (ctx : CheckState) (port : Nat) (label : String)
    (records : IO.Ref (Array Delivery.GatewayExchangeRecord))
    (chatBody streamFixture : ByteArray) (expectedRecords : Nat) : IO Unit := do
  setScenario ctx "stream-success"
  let controlBefore ← snapshot ctx
  let controlResponse ← sendStreamRawAtPort ctx port
    (rawRequestAtPort ctx port chatBody)
  assertStreamSuccess ctx (label ++ ".control") controlResponse streamFixture
    (expectedRequestId? := some "synthetic-request-id-stream")
  let controlRecorded ← waitForCondition
    (do pure ((← records.get).size >= expectedRecords)) 400
  expect ctx (label ++ ".control_recorded") controlRecorded
  let recordsAfterControl ← records.get
  expectNat ctx (label ++ ".records_after_control") expectedRecords
    recordsAfterControl.size
  match recordsAfterControl.toList.reverse with
  | controlRecord :: _ =>
      expect ctx (label ++ ".control_record_delivered")
        (controlRecord.observation.outcome == .success &&
          controlRecord.upstreamCompleted && controlRecord.delivery == .delivered)
  | [] => recordFailure ctx (label ++ ".control_record_missing")
  expectNat ctx (label ++ ".control_lookup_count") (controlBefore.1 + 1)
    (← ctx.lookups.get)
  expectNat ctx (label ++ ".control_upstream_request_count")
    (controlBefore.2 + 1) (← stubRequestCount ctx)
  checkUpstreamRequest ctx (label ++ ".control_request")
    (controlBefore.2 + 1) chatBody "text/event-stream"

private def scenarioCrossLaneCapacity (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  for name in ["cl-peer-a-paused", "cl-peer-a-capture", "cl-peer-a-closed",
      "cl-b-start", "cl-peer-b-first-chunk", "cl-a-close", "cl-b-release",
      "cl-peer-b-capture", "cl-upstream-backpressured", "cl-a-request",
      "cl-b-request", "cl-a-first-chunk-sent", "cl-b-first-chunk-sent"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  let config ← makeConfigWith ctx {
    maxInFlight := 2
    exchangeDeadlineMs := 30000
    maxResponseBytes := 65536 * 1024
    handoffDeadlineMs := 5000
    maxPendingHandoffs := 4
    streamLimits := { maxPendingEventBytes := 1024 * 1024, maxResponseBytes := none }
    onExchange := some (fun record => records.modify fun current => current.push record) }
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  let chatBody ← bodyFixture ctx "stream_true.json"
  let reasonerBody ← bodyFixture ctx "stream_true_reasoner.json"
  let streamFixture ← bodyFixture ctx "responses/stream_success.sse"
  let peerPath := ctx.fixturesDir ++ "/../stream-peer.bun.js"
  let before ← snapshot ctx
  setScenario ctx "stream-cross-lane-capacity"
  let child ← IO.Process.spawn
    { cmd := "bun"
      args := #[peerPath, "cross-lane-capacity", toString port, ctx.fixturesDir, ctx.syncDir]
      stdout := .inherit
      stderr := .inherit }
  let aPaused ← waitForPath (ctx.syncDir ++ "/cl-peer-a-paused") 1200
  expect ctx "cross-lane-capacity.a_head_paused" aPaused
  let aChunkSent ← waitForPath (ctx.syncDir ++ "/cl-a-first-chunk-sent") 400
  expect ctx "cross-lane-capacity.a_first_chunk_sent" aChunkSent
  let backpressureReady ← waitForPath (ctx.syncDir ++ "/cl-upstream-backpressured") 3200
  expect ctx "cross-lane-capacity.upstream_backpressure_observed" backpressureReady
  let backpressureText ← readSyncText ctx "cl-upstream-backpressured"
  expect ctx "cross-lane-capacity.upstream_backpressure_reached"
    (containsSubstr backpressureText "reached=true")
  emit "cross_lane_capacity_backpressure_signal"
    (trimText (String.intercalate ";" (backpressureText.splitOn "\n")))
  let activeFull ← Exchange.Runner.activeExchangeCount server.runner
  let inFlightFull ← Exchange.Runner.inFlightCount server.runner
  let recordsFull ← records.get
  let peerClosedFull ← stubField ctx (before.2 + 1) "peer_closed"
  let stubEndedFull ← stubField ctx (before.2 + 1) "stub_ended"
  let fullLabel := capacityDetectorLabel (!recordsFull.isEmpty) (peerClosedFull == "true")
  expect ctx "cross-lane-capacity.full_state_active_count" (activeFull == 1)
  expect ctx "cross-lane-capacity.full_state_inflight_count" (inFlightFull == 1)
  expectNat ctx "cross-lane-capacity.full_state_record_count" 0 recordsFull.size
  expectEq ctx "cross-lane-capacity.full_state_upstream_peer_closed" "false"
    peerClosedFull
  expectEq ctx "cross-lane-capacity.full_state_upstream_stub_ended" "false"
    stubEndedFull
  emit "cross_lane_capacity_full_detector" fullLabel
  expect ctx "cross-lane-capacity.full_detector_classifies_backpressured"
    (fullLabel == "backpressured")
  IO.FS.writeFile (ctx.syncDir ++ "/cl-b-start") "start\n"
  let bFirstChunk ← waitForPath (ctx.syncDir ++ "/cl-peer-b-first-chunk") 1200
  expect ctx "cross-lane-capacity.b_first_chunk_observed" bFirstChunk
  let activeWithB ← Exchange.Runner.activeExchangeCount server.runner
  expectNat ctx "cross-lane-capacity.active_count_with_sibling_b" 2 activeWithB
  IO.FS.writeFile (ctx.syncDir ++ "/cl-a-close") "close\n"
  let aClosed ← waitForPath (ctx.syncDir ++ "/cl-peer-a-closed") 800
  expect ctx "cross-lane-capacity.a_peer_closed" aClosed
  let aRecorded ← waitForCondition (do
      let current ← records.get
      pure (current.any fun record =>
        record.observation.requestedModel == "deepseek-reasoner")) 800
  expect ctx "cross-lane-capacity.a_settled_within_bound" aRecorded
  let upstreamClosed ← waitForStubField ctx (before.2 + 1) "peer_closed" "true" 800
  expect ctx "cross-lane-capacity.a_upstream_peer_closed" upstreamClosed
  let recordsAfterA ← records.get
  expectNat ctx "cross-lane-capacity.record_count_after_a" 1 recordsAfterA.size
  let activeAfterA ← Exchange.Runner.activeExchangeCount server.runner
  let closedLabel := capacityDetectorLabel (!recordsAfterA.isEmpty) upstreamClosed
  emit "cross_lane_capacity_closed_detector" closedLabel
  expect ctx "cross-lane-capacity.closed_detector_classifies_closed"
    (closedLabel == "closed")
  expect ctx "cross-lane-capacity.detector_distinguishes_full_from_closed"
    (fullLabel != closedLabel)
  match recordsAfterA.toList with
  | [aRecord] =>
      expect ctx "cross-lane-capacity.a_observation_cancelled"
        (aRecord.observation.outcome == .cancelled)
      expect ctx "cross-lane-capacity.a_delivery_closed_early"
        (aRecord.delivery == .closedEarly)
      expect ctx "cross-lane-capacity.a_upstream_not_completed"
        (!aRecord.upstreamCompleted)
      expect ctx "cross-lane-capacity.a_model_reasoner"
        (aRecord.observation.requestedModel == "deepseek-reasoner")
      emit "cross_lane_capacity_a_record"
        (deliveryOutcomeText aRecord.delivery ++ ":" ++
          observationOutcomeText aRecord.observation.outcome)
  | _ => recordFailure ctx "cross-lane-capacity.a_record_shape"
  expectNat ctx "cross-lane-capacity.active_count_after_a_with_b" 1 activeAfterA
  IO.FS.writeFile (ctx.syncDir ++ "/cl-b-release") "release\n"
  let bRecorded ← waitForCondition (do pure ((← records.get).size >= 2)) 800
  expect ctx "cross-lane-capacity.b_recorded" bRecorded
  let peerExit ← child.wait
  expect ctx "cross-lane-capacity.peer_exit_zero" (peerExit == 0)
  match ← readPeerCapture (ctx.syncDir ++ "/cl-peer-b-capture") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "cross_lane_capacity_b_status" (toString parsed.status)
      emit "cross_lane_capacity_b_terminal_chunk" (toString parsed.terminalChunk)
      assertStreamSuccess ctx "cross-lane-capacity.b" parsed streamFixture
        (expectedRequestId? := some "synthetic-request-id-cl-b")
  | none => recordFailure ctx "cross-lane-capacity.b_capture_missing"
  match ← readPeerCapture (ctx.syncDir ++ "/cl-peer-a-capture") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "cross_lane_capacity_a_terminal_chunk" (toString parsed.terminalChunk)
      expect ctx "cross-lane-capacity.a_wire_head_present" parsed.headPresent
      expectNat ctx "cross-lane-capacity.a_wire_status" 200 parsed.status
      expect ctx "cross-lane-capacity.a_wire_no_terminal_chunk" (!parsed.terminalChunk)
      expect ctx "cross-lane-capacity.a_wire_incomplete" (!parsed.complete)
  | none => recordFailure ctx "cross-lane-capacity.a_capture_missing"
  let finalRecords ← records.get
  expectNat ctx "cross-lane-capacity.final_record_count" 2 finalRecords.size
  let aRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-reasoner"
  let bRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-chat"
  expectNat ctx "cross-lane-capacity.a_record_count" 1 aRecords.size
  expectNat ctx "cross-lane-capacity.b_record_count" 1 bRecords.size
  match aRecords.toList, bRecords.toList with
  | [aRecord], [bRecord] =>
      expect ctx "cross-lane-capacity.a_final_cancelled_closed_early"
        (aRecord.observation.outcome == .cancelled &&
          aRecord.delivery == .closedEarly && !aRecord.upstreamCompleted)
      expect ctx "cross-lane-capacity.b_final_delivered_success"
        (bRecord.observation.outcome == .success && bRecord.upstreamCompleted &&
          bRecord.delivery == .delivered)
      expect ctx "cross-lane-capacity.ab_distinct_exchange_ids"
        (aRecord.exchangeId != bRecord.exchangeId)
  | _, _ => recordFailure ctx "cross-lane-capacity.ab_record_shape"
  expectEq ctx "cross-lane-capacity.a_upstream_stub_ended" "false"
    (← stubField ctx (before.2 + 1) "stub_ended")
  expectEq ctx "cross-lane-capacity.b_upstream_peer_closed" "false"
    (← stubField ctx (before.2 + 2) "peer_closed")
  expectEq ctx "cross-lane-capacity.b_upstream_stub_ended" "true"
    (← stubField ctx (before.2 + 2) "stub_ended")
  checkUpstreamRequest ctx "cross-lane-capacity.a_request" (before.2 + 1)
    reasonerBody "text/event-stream"
  checkUpstreamRequest ctx "cross-lane-capacity.b_request" (before.2 + 2)
    chatBody "text/event-stream"
  expectNat ctx "cross-lane-capacity.final_in_flight"
    0 (← Exchange.Runner.inFlightCount server.runner)
  setScenario ctx "stream-success"
  let controlBefore ← snapshot ctx
  let controlResponse ← sendStreamRawAtPort ctx port
    (rawRequestAtPort ctx port chatBody)
  assertStreamSuccess ctx "cross-lane-capacity.control" controlResponse streamFixture
    (expectedRequestId? := some "synthetic-request-id-stream")
  let controlRecorded ← waitForCondition (do pure ((← records.get).size >= 3)) 400
  expect ctx "cross-lane-capacity.control_recorded" controlRecorded
  let recordsAfterControl ← records.get
  expectNat ctx "cross-lane-capacity.records_after_control" 3 recordsAfterControl.size
  match recordsAfterControl.toList.reverse with
  | controlRecord :: _ =>
      expect ctx "cross-lane-capacity.control_record_delivered"
        (controlRecord.observation.outcome == .success &&
          controlRecord.upstreamCompleted && controlRecord.delivery == .delivered)
  | [] => recordFailure ctx "cross-lane-capacity.control_record_missing"
  expectNat ctx "cross-lane-capacity.control_lookup_count" (controlBefore.1 + 1)
    (← ctx.lookups.get)
  expectNat ctx "cross-lane-capacity.control_upstream_request_count"
    (controlBefore.2 + 1) (← stubRequestCount ctx)
  checkUpstreamRequest ctx "cross-lane-capacity.control_request"
    (controlBefore.2 + 1) chatBody "text/event-stream"
  expectNat ctx "cross-lane-capacity.final_active_after_control" 0
    (← Exchange.Runner.activeExchangeCount server.runner)
  let stopped ← try
      server.stop
    catch error =>
      recordFailure ctx s!"cross-lane-capacity.server_stop: {error}"
      pure (.ok ())
  match stopped with
  | .ok () => pure ()
  | .error error => recordFailure ctx s!"cross-lane-capacity.server_outcome: {error}"

private def scenarioCancelQueuedData (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  for name in ["cq-peer-a-capture", "cq-peer-a-first-chunk", "cq-peer-a-closed",
      "cq-b-start", "cq-peer-b-first-chunk", "cq-a-close", "cq-b-release",
      "cq-peer-b-capture", "cq-a-body-queued", "cq-a-request", "cq-b-request",
      "cq-a-first-chunk-sent", "cq-b-first-chunk-sent"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  let config ← makeConfigWith ctx {
    maxInFlight := 2
    exchangeDeadlineMs := 30000
    maxResponseBytes := 65536 * 1024
    handoffDeadlineMs := 5000
    maxPendingHandoffs := 4
    streamLimits := { maxPendingEventBytes := 1024 * 1024, maxResponseBytes := none }
    onExchange := some (fun record => records.modify fun current => current.push record) }
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  let chatBody ← bodyFixture ctx "stream_true.json"
  let reasonerBody ← bodyFixture ctx "stream_true_reasoner.json"
  let streamFixture ← bodyFixture ctx "responses/stream_success.sse"
  let peerPath := ctx.fixturesDir ++ "/../stream-peer.bun.js"
  let before ← snapshot ctx
  setScenario ctx "stream-cancel-queued"
  let child ← IO.Process.spawn
    { cmd := "bun"
      args := #[peerPath, "cancel-queued-data", toString port, ctx.fixturesDir, ctx.syncDir]
      stdout := .inherit
      stderr := .inherit }
  let aFirstChunk ← waitForPath (ctx.syncDir ++ "/cq-peer-a-first-chunk") 1200
  expect ctx "cancel-queued-data.a_first_chunk_observed" aFirstChunk
  let queuedReady ← waitForPath (ctx.syncDir ++ "/cq-a-body-queued") 3200
  expect ctx "cancel-queued-data.queued_body_data_observed" queuedReady
  let queuedText ← readSyncText ctx "cq-a-body-queued"
  expect ctx "cancel-queued-data.queued_body_data_byte_queued"
    (containsSubstr queuedText "reached=true")
  emit "cancel_queued_data_body_signal"
    (trimText (String.intercalate ";" (queuedText.splitOn "\n")))
  let activeFull ← Exchange.Runner.activeExchangeCount server.runner
  let recordsFull ← records.get
  let peerClosedFull ← stubField ctx (before.2 + 1) "peer_closed"
  expect ctx "cancel-queued-data.full_state_active_count" (activeFull == 1)
  expectNat ctx "cancel-queued-data.full_state_record_count" 0 recordsFull.size
  expectEq ctx "cancel-queued-data.full_state_upstream_peer_closed" "false"
    peerClosedFull
  IO.FS.writeFile (ctx.syncDir ++ "/cq-b-start") "start\n"
  let bFirstChunk ← waitForPath (ctx.syncDir ++ "/cq-peer-b-first-chunk") 1200
  expect ctx "cancel-queued-data.b_first_chunk_observed" bFirstChunk
  let activeWithB ← Exchange.Runner.activeExchangeCount server.runner
  expectNat ctx "cancel-queued-data.active_count_with_sibling_b" 2 activeWithB
  IO.FS.writeFile (ctx.syncDir ++ "/cq-a-close") "close\n"
  let aClosed ← waitForPath (ctx.syncDir ++ "/cq-peer-a-closed") 800
  expect ctx "cancel-queued-data.a_peer_closed" aClosed
  let upstreamClosed ← waitForStubField ctx (before.2 + 1) "peer_closed" "true" 800
  expect ctx "cancel-queued-data.a_upstream_closed_within_bound" upstreamClosed
  let aRecorded ← waitForCondition (do
      let current ← records.get
      pure (current.any fun record =>
        record.observation.requestedModel == "deepseek-reasoner")) 800
  expect ctx "cancel-queued-data.a_settled_within_bound" aRecorded
  let recordsAfterA ← records.get
  expectNat ctx "cancel-queued-data.record_count_after_a" 1 recordsAfterA.size
  match recordsAfterA.toList with
  | [aRecord] =>
      expect ctx "cancel-queued-data.a_observation_cancelled"
        (aRecord.observation.outcome == .cancelled)
      expect ctx "cancel-queued-data.a_delivery_closed_early"
        (aRecord.delivery == .closedEarly)
      expect ctx "cancel-queued-data.a_upstream_not_completed"
        (!aRecord.upstreamCompleted)
      emit "cancel_queued_data_a_record"
        (deliveryOutcomeText aRecord.delivery ++ ":" ++
          observationOutcomeText aRecord.observation.outcome)
  | _ => recordFailure ctx "cancel-queued-data.a_record_shape"
  expectNat ctx "cancel-queued-data.active_count_after_a_with_b" 1
    (← Exchange.Runner.activeExchangeCount server.runner)
  match ← readPeerCapture (ctx.syncDir ++ "/cq-peer-a-capture") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "cancel_queued_data_a_terminal_chunk" (toString parsed.terminalChunk)
      expect ctx "cancel-queued-data.a_wire_head_present" parsed.headPresent
      expectNat ctx "cancel-queued-data.a_wire_status" 200 parsed.status
      expect ctx "cancel-queued-data.a_wire_decoded_prefix_nonempty"
        (!parsed.decoded.isEmpty)
      expect ctx "cancel-queued-data.a_wire_no_terminal_chunk" (!parsed.terminalChunk)
      expect ctx "cancel-queued-data.a_wire_incomplete" (!parsed.complete)
  | none => recordFailure ctx "cancel-queued-data.a_capture_missing"
  expectEq ctx "cancel-queued-data.a_upstream_stub_ended" "false"
    (← stubField ctx (before.2 + 1) "stub_ended")
  IO.FS.writeFile (ctx.syncDir ++ "/cq-b-release") "release\n"
  let bRecorded ← waitForCondition (do pure ((← records.get).size >= 2)) 800
  expect ctx "cancel-queued-data.b_recorded" bRecorded
  let peerExit ← child.wait
  expect ctx "cancel-queued-data.peer_exit_zero" (peerExit == 0)
  match ← readPeerCapture (ctx.syncDir ++ "/cq-peer-b-capture") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "cancel_queued_data_b_status" (toString parsed.status)
      emit "cancel_queued_data_b_terminal_chunk" (toString parsed.terminalChunk)
      assertStreamSuccess ctx "cancel-queued-data.b" parsed streamFixture
        (expectedRequestId? := some "synthetic-request-id-cq-b")
  | none => recordFailure ctx "cancel-queued-data.b_capture_missing"
  let finalRecords ← records.get
  expectNat ctx "cancel-queued-data.final_record_count" 2 finalRecords.size
  let aRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-reasoner"
  let bRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-chat"
  expectNat ctx "cancel-queued-data.a_record_count" 1 aRecords.size
  expectNat ctx "cancel-queued-data.b_record_count" 1 bRecords.size
  match aRecords.toList, bRecords.toList with
  | [aRecord], [bRecord] =>
      expect ctx "cancel-queued-data.a_final_cancelled_closed_early"
        (aRecord.observation.outcome == .cancelled &&
          aRecord.delivery == .closedEarly && !aRecord.upstreamCompleted)
      expect ctx "cancel-queued-data.b_final_delivered_success"
        (bRecord.observation.outcome == .success && bRecord.upstreamCompleted &&
          bRecord.delivery == .delivered)
      expect ctx "cancel-queued-data.ab_distinct_exchange_ids"
        (aRecord.exchangeId != bRecord.exchangeId)
  | _, _ => recordFailure ctx "cancel-queued-data.ab_record_shape"
  expectEq ctx "cancel-queued-data.b_upstream_peer_closed" "false"
    (← stubField ctx (before.2 + 2) "peer_closed")
  expectEq ctx "cancel-queued-data.b_upstream_stub_ended" "true"
    (← stubField ctx (before.2 + 2) "stub_ended")
  checkUpstreamRequest ctx "cancel-queued-data.a_request" (before.2 + 1)
    reasonerBody "text/event-stream"
  checkUpstreamRequest ctx "cancel-queued-data.b_request" (before.2 + 2)
    chatBody "text/event-stream"
  expectNat ctx "cancel-queued-data.final_in_flight"
    0 (← Exchange.Runner.inFlightCount server.runner)
  setScenario ctx "stream-success"
  let controlBefore ← snapshot ctx
  let controlResponse ← sendStreamRawAtPort ctx port
    (rawRequestAtPort ctx port chatBody)
  assertStreamSuccess ctx "cancel-queued-data.control" controlResponse streamFixture
    (expectedRequestId? := some "synthetic-request-id-stream")
  let controlRecorded ← waitForCondition (do pure ((← records.get).size >= 3)) 400
  expect ctx "cancel-queued-data.control_recorded" controlRecorded
  let recordsAfterControl ← records.get
  expectNat ctx "cancel-queued-data.records_after_control" 3
    recordsAfterControl.size
  match recordsAfterControl.toList.reverse with
  | controlRecord :: _ =>
      expect ctx "cancel-queued-data.control_record_delivered"
        (controlRecord.observation.outcome == .success &&
          controlRecord.upstreamCompleted && controlRecord.delivery == .delivered)
  | [] => recordFailure ctx "cancel-queued-data.control_record_missing"
  expectNat ctx "cancel-queued-data.control_lookup_count" (controlBefore.1 + 1)
    (← ctx.lookups.get)
  expectNat ctx "cancel-queued-data.control_upstream_request_count"
    (controlBefore.2 + 1) (← stubRequestCount ctx)
  checkUpstreamRequest ctx "cancel-queued-data.control_request"
    (controlBefore.2 + 1) chatBody "text/event-stream"
  expectNat ctx "cancel-queued-data.final_active_after_control" 0
    (← Exchange.Runner.activeExchangeCount server.runner)
  let stopped ← try
      server.stop
    catch error =>
      recordFailure ctx s!"cancel-queued-data.server_stop: {error}"
      pure (.ok ())
  match stopped with
  | .ok () => pure ()
  | .error error => recordFailure ctx s!"cancel-queued-data.server_outcome: {error}"

private def scenarioStallAfterChunk (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  for name in ["sac-a-request", "sac-a-first-chunk-sent", "sac-a-release",
      "sac-b-request", "sac-b-start", "sac-peer-a-prefix", "sac-peer-a-first-chunk",
      "sac-peer-a-capture", "sac-peer-a-complete", "sac-peer-b-capture",
      "sac-peer-b-complete"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  let config ← stallScenarioConfig ctx records
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  let chatBody ← bodyFixture ctx "stream_true.json"
  let reasonerBody ← bodyFixture ctx "stream_true_reasoner.json"
  let streamFixture ← bodyFixture ctx "responses/stream_success.sse"
  let before ← snapshot ctx
  let aRequestId := "synthetic-request-id-sac-a"
  let bRequestId := "synthetic-request-id-sac-b"
  setScenario ctx "stream-stall-after-chunk"
  let peerPath := ctx.fixturesDir ++ "/../stream-peer.bun.js"
  let child ← IO.Process.spawn
    { cmd := "bun"
      args := #[peerPath, "stall-after-chunk", toString port, ctx.fixturesDir, ctx.syncDir]
      stdout := .inherit
      stderr := .inherit }
  let aObserved ← waitForPath (ctx.syncDir ++ "/sac-peer-a-first-chunk") 1200
  expect ctx "stall-after-chunk.a_first_chunk_observed" aObserved
  let aStubChunk ← waitForPath (ctx.syncDir ++ "/sac-a-first-chunk-sent") 400
  expect ctx "stall-after-chunk.a_stub_first_chunk_sent" aStubChunk
  expectNat ctx "stall-after-chunk.records_while_a_held" 0 (← records.get).size
  expectNat ctx "stall-after-chunk.active_while_a_held" 1
    (← Exchange.Runner.activeExchangeCount server.runner)
  expectNat ctx "stall-after-chunk.in_flight_while_a_held" 1
    (← Exchange.Runner.inFlightCount server.runner)
  IO.FS.writeFile (ctx.syncDir ++ "/sac-b-start") "start\n"
  let bComplete ← waitForPath (ctx.syncDir ++ "/sac-peer-b-complete") 2000
  expect ctx "stall-after-chunk.b_wire_complete" bComplete
  let bRecorded ← waitForCondition (do
      let current ← records.get
      pure (current.any fun record =>
        record.observation.requestedModel == "deepseek-chat")) 600
  expect ctx "stall-after-chunk.b_recorded_before_a_release" bRecorded
  match ← readPeerCapture (ctx.syncDir ++ "/sac-peer-b-capture") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "stall_after_chunk_b_terminal_chunk" (toString parsed.terminalChunk)
      assertStreamSuccess ctx "stall-after-chunk.b" parsed streamFixture
        (expectedRequestId? := some bRequestId)
  | none => recordFailure ctx "stall-after-chunk.b_capture_missing"
  match ← readPeerCapture (ctx.syncDir ++ "/sac-peer-a-prefix") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "stall_after_chunk_a_prefix_terminal_chunk" (toString parsed.terminalChunk)
      expect ctx "stall-after-chunk.a_prefix_head_present" parsed.headPresent
      expectNat ctx "stall-after-chunk.a_prefix_status" 200 parsed.status
      expect ctx "stall-after-chunk.a_prefix_decoded_nonempty" (!parsed.decoded.isEmpty)
      expect ctx "stall-after-chunk.a_prefix_no_terminal_chunk" (!parsed.terminalChunk)
      expect ctx "stall-after-chunk.a_prefix_incomplete" (!parsed.complete)
      expect ctx "stall-after-chunk.a_prefix_is_fixture_prefix"
        (isBytePrefix parsed.decoded streamFixture)
  | none => recordFailure ctx "stall-after-chunk.a_prefix_missing"
  let recordsHeld ← records.get
  expectNat ctx "stall-after-chunk.records_before_a_release" 1 recordsHeld.size
  expect ctx "stall-after-chunk.a_record_absent_before_release"
    (!(recordsHeld.any fun record =>
        record.observation.requestedModel == "deepseek-reasoner"))
  expect ctx "stall-after-chunk.record_detector_control_sees_b"
    (recordsHeld.any fun record =>
      record.observation.requestedModel == "deepseek-chat" &&
        record.observation.outcome == .success && record.upstreamCompleted &&
        record.delivery == .delivered)
  expectNat ctx "stall-after-chunk.request_count_before_release" (before.2 + 2)
    (← stubRequestCount ctx)
  expectNat ctx "stall-after-chunk.lookup_count_before_release" (before.1 + 2)
    (← ctx.lookups.get)
  checkUpstreamRequest ctx "stall-after-chunk.a_request" (before.2 + 1)
    reasonerBody "text/event-stream"
  checkUpstreamRequest ctx "stall-after-chunk.b_request" (before.2 + 2)
    chatBody "text/event-stream"
  expectEq ctx "stall-after-chunk.a_upstream_peer_closed_while_held" "false"
    (← stubField ctx (before.2 + 1) "peer_closed")
  expectEq ctx "stall-after-chunk.a_upstream_stub_ended_while_held" "false"
    (← stubField ctx (before.2 + 1) "stub_ended")
  IO.FS.writeFile (ctx.syncDir ++ "/sac-a-release") "release\n"
  let aCompleted ← waitForPath (ctx.syncDir ++ "/sac-peer-a-complete") 2000
  expect ctx "stall-after-chunk.a_wire_complete_after_release" aCompleted
  let peerExit ← child.wait
  expect ctx "stall-after-chunk.peer_exit_zero" (peerExit == 0)
  match ← readPeerCapture (ctx.syncDir ++ "/sac-peer-a-capture") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "stall_after_chunk_a_terminal_chunk" (toString parsed.terminalChunk)
      assertStreamSuccess ctx "stall-after-chunk.a" parsed streamFixture
        (expectedRequestId? := some aRequestId)
  | none => recordFailure ctx "stall-after-chunk.a_capture_missing"
  let aRecorded ← waitForCondition (do pure ((← records.get).size >= 2)) 600
  expect ctx "stall-after-chunk.a_recorded_after_release" aRecorded
  IO.sleep 120
  let finalRecords ← records.get
  expectNat ctx "stall-after-chunk.final_record_count" 2 finalRecords.size
  let aRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-reasoner"
  let bRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-chat"
  expectNat ctx "stall-after-chunk.a_record_count" 1 aRecords.size
  expectNat ctx "stall-after-chunk.b_record_count" 1 bRecords.size
  match aRecords.toList, bRecords.toList with
  | [aRecord], [bRecord] =>
      expect ctx "stall-after-chunk.a_final_delivered_success"
        (aRecord.observation.outcome == .success && aRecord.upstreamCompleted &&
          aRecord.delivery == .delivered && aRecord.observation.usage.availability == .complete &&
          aRecord.observation.usage.input == .known 11 &&
          aRecord.observation.usage.output == .known 7 &&
          aRecord.observation.usage.totalReported == .known 18)
      expect ctx "stall-after-chunk.b_final_delivered_success"
        (bRecord.observation.outcome == .success && bRecord.upstreamCompleted &&
          bRecord.delivery == .delivered && bRecord.observation.usage.availability == .complete &&
          bRecord.observation.usage.input == .known 11 &&
          bRecord.observation.usage.output == .known 7 &&
          bRecord.observation.usage.totalReported == .known 18)
      expect ctx "stall-after-chunk.ab_distinct_exchange_ids"
        (aRecord.exchangeId != bRecord.exchangeId)
  | _, _ => recordFailure ctx "stall-after-chunk.ab_record_shape"
  expectEq ctx "stall-after-chunk.a_upstream_peer_closed" "false"
    (← stubField ctx (before.2 + 1) "peer_closed")
  expectEq ctx "stall-after-chunk.a_upstream_stub_ended" "true"
    (← stubField ctx (before.2 + 1) "stub_ended")
  expectEq ctx "stall-after-chunk.b_upstream_peer_closed" "false"
    (← stubField ctx (before.2 + 2) "peer_closed")
  expectEq ctx "stall-after-chunk.b_upstream_stub_ended" "true"
    (← stubField ctx (before.2 + 2) "stub_ended")
  expectNat ctx "stall-after-chunk.final_request_count" (before.2 + 2)
    (← stubRequestCount ctx)
  expectNat ctx "stall-after-chunk.final_lookup_count" (before.1 + 2)
    (← ctx.lookups.get)
  expectNat ctx "stall-after-chunk.final_in_flight" 0
    (← Exchange.Runner.inFlightCount server.runner)
  expectNat ctx "stall-after-chunk.final_active" 0
    (← Exchange.Runner.activeExchangeCount server.runner)
  checkStallControlExchange ctx port "stall-after-chunk" records chatBody
    streamFixture 3
  expectNat ctx "stall-after-chunk.final_active_after_control" 0
    (← Exchange.Runner.activeExchangeCount server.runner)
  let stopped ← try
      server.stop
    catch error =>
      recordFailure ctx s!"stall-after-chunk.server_stop: {error}"
      pure (.ok ())
  match stopped with
  | .ok () => pure ()
  | .error error => recordFailure ctx s!"stall-after-chunk.server_outcome: {error}"

private def scenarioStallWaitingHeaders (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  for name in ["swh-a-request", "swh-a-release", "swh-b-request", "swh-b-start",
      "swh-peer-a-prefix", "swh-peer-a-held", "swh-peer-a-capture",
      "swh-peer-a-complete", "swh-peer-b-capture", "swh-peer-b-complete"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  let config ← stallScenarioConfig ctx records
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  let chatBody ← bodyFixture ctx "stream_true.json"
  let reasonerBody ← bodyFixture ctx "stream_true_reasoner.json"
  let streamFixture ← bodyFixture ctx "responses/stream_success.sse"
  let before ← snapshot ctx
  let aRequestId := "synthetic-request-id-swh-a"
  let bRequestId := "synthetic-request-id-swh-b"
  setScenario ctx "stream-stall-waiting-headers"
  let peerPath := ctx.fixturesDir ++ "/../stream-peer.bun.js"
  let child ← IO.Process.spawn
    { cmd := "bun"
      args := #[peerPath, "stall-waiting-headers", toString port, ctx.fixturesDir, ctx.syncDir]
      stdout := .inherit
      stderr := .inherit }
  let aHeld ← waitForPath (ctx.syncDir ++ "/swh-peer-a-held") 1200
  expect ctx "stall-waiting-headers.a_upstream_request_held" aHeld
  expectNat ctx "stall-waiting-headers.records_while_a_held" 0 (← records.get).size
  expectNat ctx "stall-waiting-headers.active_while_a_held" 1
    (← Exchange.Runner.activeExchangeCount server.runner)
  IO.FS.writeFile (ctx.syncDir ++ "/swh-b-start") "start\n"
  let bComplete ← waitForPath (ctx.syncDir ++ "/swh-peer-b-complete") 2000
  expect ctx "stall-waiting-headers.b_wire_complete" bComplete
  let bRecorded ← waitForCondition (do
      let current ← records.get
      pure (current.any fun record =>
        record.observation.requestedModel == "deepseek-chat")) 600
  expect ctx "stall-waiting-headers.b_recorded_before_a_head_release" bRecorded
  match ← readPeerCapture (ctx.syncDir ++ "/swh-peer-b-capture") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "stall_waiting_headers_b_terminal_chunk" (toString parsed.terminalChunk)
      assertStreamSuccess ctx "stall-waiting-headers.b" parsed streamFixture
        (expectedRequestId? := some bRequestId)
  | none => recordFailure ctx "stall-waiting-headers.b_capture_missing"
  match ← readPeerCapture (ctx.syncDir ++ "/swh-peer-a-prefix") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "stall_waiting_headers_a_prefix_size" (toString bytes.size)
      expectNat ctx "stall-waiting-headers.a_prefix_size" 0 bytes.size
      expect ctx "stall-waiting-headers.a_prefix_no_head" (!parsed.headPresent)
      expect ctx "stall-waiting-headers.a_prefix_no_terminal_chunk" (!parsed.terminalChunk)
      expect ctx "stall-waiting-headers.a_prefix_incomplete" (!parsed.complete)
  | none => recordFailure ctx "stall-waiting-headers.a_prefix_missing"
  let recordsHeld ← records.get
  expectNat ctx "stall-waiting-headers.records_before_a_release" 1 recordsHeld.size
  expect ctx "stall-waiting-headers.a_record_absent_before_head_release"
    (!(recordsHeld.any fun record =>
        record.observation.requestedModel == "deepseek-reasoner"))
  expect ctx "stall-waiting-headers.record_detector_control_sees_b"
    (recordsHeld.any fun record =>
      record.observation.requestedModel == "deepseek-chat" &&
        record.observation.outcome == .success && record.upstreamCompleted &&
        record.delivery == .delivered)
  expectNat ctx "stall-waiting-headers.request_count_before_release" (before.2 + 2)
    (← stubRequestCount ctx)
  expectNat ctx "stall-waiting-headers.lookup_count_before_release" (before.1 + 2)
    (← ctx.lookups.get)
  checkUpstreamRequest ctx "stall-waiting-headers.a_request" (before.2 + 1)
    reasonerBody "text/event-stream"
  checkUpstreamRequest ctx "stall-waiting-headers.b_request" (before.2 + 2)
    chatBody "text/event-stream"
  expectEq ctx "stall-waiting-headers.a_upstream_peer_closed_while_held" "false"
    (← stubField ctx (before.2 + 1) "peer_closed")
  expectEq ctx "stall-waiting-headers.a_upstream_stub_ended_while_held" "false"
    (← stubField ctx (before.2 + 1) "stub_ended")
  IO.FS.writeFile (ctx.syncDir ++ "/swh-a-release") "release\n"
  let aCompleted ← waitForPath (ctx.syncDir ++ "/swh-peer-a-complete") 2000
  expect ctx "stall-waiting-headers.a_wire_complete_after_release" aCompleted
  let peerExit ← child.wait
  expect ctx "stall-waiting-headers.peer_exit_zero" (peerExit == 0)
  match ← readPeerCapture (ctx.syncDir ++ "/swh-peer-a-capture") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "stall_waiting_headers_a_terminal_chunk" (toString parsed.terminalChunk)
      assertStreamSuccess ctx "stall-waiting-headers.a" parsed streamFixture
        (expectedRequestId? := some aRequestId)
  | none => recordFailure ctx "stall-waiting-headers.a_capture_missing"
  let aRecorded ← waitForCondition (do pure ((← records.get).size >= 2)) 600
  expect ctx "stall-waiting-headers.a_recorded_after_release" aRecorded
  IO.sleep 120
  let finalRecords ← records.get
  expectNat ctx "stall-waiting-headers.final_record_count" 2 finalRecords.size
  let aRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-reasoner"
  let bRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-chat"
  expectNat ctx "stall-waiting-headers.a_record_count" 1 aRecords.size
  expectNat ctx "stall-waiting-headers.b_record_count" 1 bRecords.size
  match aRecords.toList, bRecords.toList with
  | [aRecord], [bRecord] =>
      expect ctx "stall-waiting-headers.a_final_delivered_success"
        (aRecord.observation.outcome == .success && aRecord.upstreamCompleted &&
          aRecord.delivery == .delivered &&
          aRecord.observation.usage.availability == .complete &&
          aRecord.observation.usage.input == .known 11 &&
          aRecord.observation.usage.output == .known 7 &&
          aRecord.observation.usage.totalReported == .known 18)
      expect ctx "stall-waiting-headers.b_final_delivered_success"
        (bRecord.observation.outcome == .success && bRecord.upstreamCompleted &&
          bRecord.delivery == .delivered &&
          bRecord.observation.usage.availability == .complete &&
          bRecord.observation.usage.input == .known 11 &&
          bRecord.observation.usage.output == .known 7 &&
          bRecord.observation.usage.totalReported == .known 18)
      expect ctx "stall-waiting-headers.ab_distinct_exchange_ids"
        (aRecord.exchangeId != bRecord.exchangeId)
  | _, _ => recordFailure ctx "stall-waiting-headers.ab_record_shape"
  expectEq ctx "stall-waiting-headers.a_upstream_peer_closed" "false"
    (← stubField ctx (before.2 + 1) "peer_closed")
  expectEq ctx "stall-waiting-headers.a_upstream_stub_ended" "true"
    (← stubField ctx (before.2 + 1) "stub_ended")
  expectEq ctx "stall-waiting-headers.b_upstream_peer_closed" "false"
    (← stubField ctx (before.2 + 2) "peer_closed")
  expectEq ctx "stall-waiting-headers.b_upstream_stub_ended" "true"
    (← stubField ctx (before.2 + 2) "stub_ended")
  expectNat ctx "stall-waiting-headers.final_request_count" (before.2 + 2)
    (← stubRequestCount ctx)
  expectNat ctx "stall-waiting-headers.final_lookup_count" (before.1 + 2)
    (← ctx.lookups.get)
  expectNat ctx "stall-waiting-headers.final_in_flight" 0
    (← Exchange.Runner.inFlightCount server.runner)
  expectNat ctx "stall-waiting-headers.final_active" 0
    (← Exchange.Runner.activeExchangeCount server.runner)
  checkStallControlExchange ctx port "stall-waiting-headers" records chatBody
    streamFixture 3
  expectNat ctx "stall-waiting-headers.final_active_after_control" 0
    (← Exchange.Runner.activeExchangeCount server.runner)
  let stopped ← try
      server.stop
    catch error =>
      recordFailure ctx s!"stall-waiting-headers.server_stop: {error}"
      pure (.ok ())
  match stopped with
  | .ok () => pure ()
  | .error error => recordFailure ctx s!"stall-waiting-headers.server_outcome: {error}"

private def scenarioStallDownstreamWrites (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  for name in ["sdw-a-request", "sdw-a-first-chunk-sent", "sdw-a-upstream-backpressured",
      "sdw-b-request", "sdw-b-start", "sdw-a-close", "sdw-peer-a-prefix",
      "sdw-peer-a-paused", "sdw-peer-a-closed", "sdw-peer-b-capture",
      "sdw-peer-b-complete"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  let config ← stallScenarioConfig ctx records
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  let chatBody ← bodyFixture ctx "stream_true.json"
  let reasonerBody ← bodyFixture ctx "stream_true_reasoner.json"
  let streamFixture ← bodyFixture ctx "responses/stream_success.sse"
  let before ← snapshot ctx
  let bRequestId := "synthetic-request-id-sdw-b"
  setScenario ctx "stream-stall-downstream-writes"
  let peerPath := ctx.fixturesDir ++ "/../stream-peer.bun.js"
  let child ← IO.Process.spawn
    { cmd := "bun"
      args := #[peerPath, "stall-downstream-writes", toString port, ctx.fixturesDir, ctx.syncDir]
      stdout := .inherit
      stderr := .inherit }
  let aPaused ← waitForPath (ctx.syncDir ++ "/sdw-peer-a-paused") 1200
  expect ctx "stall-downstream-writes.a_head_paused" aPaused
  let aChunkSent ← waitForPath (ctx.syncDir ++ "/sdw-a-first-chunk-sent") 800
  expect ctx "stall-downstream-writes.a_first_chunk_sent" aChunkSent
  let backpressureReady ← waitForPath
    (ctx.syncDir ++ "/sdw-a-upstream-backpressured") 3200
  expect ctx "stall-downstream-writes.upstream_backpressure_observed" backpressureReady
  let backpressureText ← readSyncText ctx "sdw-a-upstream-backpressured"
  expect ctx "stall-downstream-writes.upstream_backpressure_reached"
    (containsSubstr backpressureText "reached=true")
  emit "stall_downstream_writes_backpressure_signal"
    (trimText (String.intercalate ";" (backpressureText.splitOn "\n")))
  expectNat ctx "stall-downstream-writes.records_while_a_paused" 0
    (← records.get).size
  expectNat ctx "stall-downstream-writes.active_while_a_paused" 1
    (← Exchange.Runner.activeExchangeCount server.runner)
  expectNat ctx "stall-downstream-writes.in_flight_while_a_paused" 1
    (← Exchange.Runner.inFlightCount server.runner)
  expectEq ctx "stall-downstream-writes.a_upstream_peer_closed_while_paused" "false"
    (← stubField ctx (before.2 + 1) "peer_closed")
  IO.FS.writeFile (ctx.syncDir ++ "/sdw-b-start") "start\n"
  let bComplete ← waitForPath (ctx.syncDir ++ "/sdw-peer-b-complete") 2000
  expect ctx "stall-downstream-writes.b_wire_complete" bComplete
  let bRecorded ← waitForCondition (do
      let current ← records.get
      pure (current.any fun record =>
        record.observation.requestedModel == "deepseek-chat")) 600
  expect ctx "stall-downstream-writes.b_recorded_before_a_close" bRecorded
  match ← readPeerCapture (ctx.syncDir ++ "/sdw-peer-b-capture") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "stall_downstream_writes_b_terminal_chunk" (toString parsed.terminalChunk)
      assertStreamSuccess ctx "stall-downstream-writes.b" parsed streamFixture
        (expectedRequestId? := some bRequestId)
  | none => recordFailure ctx "stall-downstream-writes.b_capture_missing"
  match ← readPeerCapture (ctx.syncDir ++ "/sdw-peer-a-prefix") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "stall_downstream_writes_a_prefix_terminal_chunk" (toString parsed.terminalChunk)
      expect ctx "stall-downstream-writes.a_prefix_head_present" parsed.headPresent
      expectNat ctx "stall-downstream-writes.a_prefix_status" 200 parsed.status
      expect ctx "stall-downstream-writes.a_prefix_no_terminal_chunk" (!parsed.terminalChunk)
      expect ctx "stall-downstream-writes.a_prefix_incomplete" (!parsed.complete)
  | none => recordFailure ctx "stall-downstream-writes.a_prefix_missing"
  let recordsHeld ← records.get
  expectNat ctx "stall-downstream-writes.records_before_a_close" 1 recordsHeld.size
  expect ctx "stall-downstream-writes.a_record_absent_before_close"
    (!(recordsHeld.any fun record =>
        record.observation.requestedModel == "deepseek-reasoner"))
  expect ctx "stall-downstream-writes.record_detector_control_sees_b"
    (recordsHeld.any fun record =>
      record.observation.requestedModel == "deepseek-chat" &&
        record.observation.outcome == .success && record.upstreamCompleted &&
        record.delivery == .delivered)
  expectNat ctx "stall-downstream-writes.request_count_before_close" (before.2 + 2)
    (← stubRequestCount ctx)
  expectNat ctx "stall-downstream-writes.lookup_count_before_close" (before.1 + 2)
    (← ctx.lookups.get)
  checkUpstreamRequest ctx "stall-downstream-writes.a_request" (before.2 + 1)
    reasonerBody "text/event-stream"
  checkUpstreamRequest ctx "stall-downstream-writes.b_request" (before.2 + 2)
    chatBody "text/event-stream"
  IO.FS.writeFile (ctx.syncDir ++ "/sdw-a-close") "close\n"
  let aClosed ← waitForPath (ctx.syncDir ++ "/sdw-peer-a-closed") 800
  expect ctx "stall-downstream-writes.a_peer_closed" aClosed
  let upstreamClosed ← waitForStubField ctx (before.2 + 1) "peer_closed" "true" 800
  expect ctx "stall-downstream-writes.a_upstream_peer_closed" upstreamClosed
  let aRecorded ← waitForCondition (do
      let current ← records.get
      pure (current.any fun record =>
        record.observation.requestedModel == "deepseek-reasoner")) 800
  expect ctx "stall-downstream-writes.a_settled" aRecorded
  let peerExit ← child.wait
  expect ctx "stall-downstream-writes.peer_exit_zero" (peerExit == 0)
  IO.sleep 120
  let finalRecords ← records.get
  expectNat ctx "stall-downstream-writes.final_record_count" 2 finalRecords.size
  let aRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-reasoner"
  let bRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-chat"
  expectNat ctx "stall-downstream-writes.a_record_count" 1 aRecords.size
  expectNat ctx "stall-downstream-writes.b_record_count" 1 bRecords.size
  match aRecords.toList, bRecords.toList with
  | [aRecord], [bRecord] =>
      expect ctx "stall-downstream-writes.a_final_cancelled_closed_early"
        (aRecord.observation.outcome == .cancelled &&
          aRecord.delivery == .closedEarly && !aRecord.upstreamCompleted)
      expect ctx "stall-downstream-writes.b_final_delivered_success"
        (bRecord.observation.outcome == .success && bRecord.upstreamCompleted &&
          bRecord.delivery == .delivered &&
          bRecord.observation.usage.availability == .complete &&
          bRecord.observation.usage.input == .known 11 &&
          bRecord.observation.usage.output == .known 7 &&
          bRecord.observation.usage.totalReported == .known 18)
      expect ctx "stall-downstream-writes.ab_distinct_exchange_ids"
        (aRecord.exchangeId != bRecord.exchangeId)
  | _, _ => recordFailure ctx "stall-downstream-writes.ab_record_shape"
  expectEq ctx "stall-downstream-writes.a_upstream_stub_ended" "false"
    (← stubField ctx (before.2 + 1) "stub_ended")
  expectEq ctx "stall-downstream-writes.b_upstream_peer_closed" "false"
    (← stubField ctx (before.2 + 2) "peer_closed")
  expectEq ctx "stall-downstream-writes.b_upstream_stub_ended" "true"
    (← stubField ctx (before.2 + 2) "stub_ended")
  expectNat ctx "stall-downstream-writes.final_request_count" (before.2 + 2)
    (← stubRequestCount ctx)
  expectNat ctx "stall-downstream-writes.final_lookup_count" (before.1 + 2)
    (← ctx.lookups.get)
  expectNat ctx "stall-downstream-writes.final_in_flight" 0
    (← Exchange.Runner.inFlightCount server.runner)
  expectNat ctx "stall-downstream-writes.final_active" 0
    (← Exchange.Runner.activeExchangeCount server.runner)
  checkStallControlExchange ctx port "stall-downstream-writes" records chatBody
    streamFixture 3
  expectNat ctx "stall-downstream-writes.final_active_after_control" 0
    (← Exchange.Runner.activeExchangeCount server.runner)
  let stopped ← try
      server.stop
    catch error =>
      recordFailure ctx s!"stall-downstream-writes.server_stop: {error}"
      pure (.ok ())
  match stopped with
  | .ok () => pure ()
  | .error error => recordFailure ctx s!"stall-downstream-writes.server_outcome: {error}"

private def scenarioStallCancelled (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  for name in ["sca-a-request", "sca-a-first-chunk-sent", "sca-b-request",
      "sca-b-start", "sca-a-close", "sca-peer-a-prefix",
      "sca-peer-a-first-chunk", "sca-peer-a-closed", "sca-peer-b-capture",
      "sca-peer-b-complete"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  let config ← stallScenarioConfig ctx records
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  let chatBody ← bodyFixture ctx "stream_true.json"
  let reasonerBody ← bodyFixture ctx "stream_true_reasoner.json"
  let streamFixture ← bodyFixture ctx "responses/stream_success.sse"
  let before ← snapshot ctx
  let bRequestId := "synthetic-request-id-sca-b"
  setScenario ctx "stream-stall-cancelled"
  let peerPath := ctx.fixturesDir ++ "/../stream-peer.bun.js"
  let child ← IO.Process.spawn
    { cmd := "bun"
      args := #[peerPath, "stall-cancelled", toString port, ctx.fixturesDir, ctx.syncDir]
      stdout := .inherit
      stderr := .inherit }
  let aFirstChunk ← waitForPath (ctx.syncDir ++ "/sca-peer-a-first-chunk") 1200
  expect ctx "stall-cancelled.a_first_chunk_observed" aFirstChunk
  let aStubChunk ← waitForPath (ctx.syncDir ++ "/sca-a-first-chunk-sent") 400
  expect ctx "stall-cancelled.a_stub_first_chunk_sent" aStubChunk
  expectNat ctx "stall-cancelled.records_while_a_held" 0 (← records.get).size
  expectNat ctx "stall-cancelled.active_while_a_held" 1
    (← Exchange.Runner.activeExchangeCount server.runner)
  expectNat ctx "stall-cancelled.in_flight_while_a_held" 1
    (← Exchange.Runner.inFlightCount server.runner)
  expectEq ctx "stall-cancelled.a_upstream_peer_closed_while_held" "false"
    (← stubField ctx (before.2 + 1) "peer_closed")
  expectEq ctx "stall-cancelled.a_upstream_stub_ended_while_held" "false"
    (← stubField ctx (before.2 + 1) "stub_ended")
  match ← readPeerCapture (ctx.syncDir ++ "/sca-peer-a-prefix") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "stall_cancelled_a_prefix_terminal_chunk" (toString parsed.terminalChunk)
      expect ctx "stall-cancelled.a_prefix_head_present" parsed.headPresent
      expectNat ctx "stall-cancelled.a_prefix_status" 200 parsed.status
      expect ctx "stall-cancelled.a_prefix_decoded_nonempty" (!parsed.decoded.isEmpty)
      expect ctx "stall-cancelled.a_prefix_no_terminal_chunk" (!parsed.terminalChunk)
      expect ctx "stall-cancelled.a_prefix_incomplete" (!parsed.complete)
      expect ctx "stall-cancelled.a_prefix_is_fixture_prefix"
        (isBytePrefix parsed.decoded streamFixture)
  | none => recordFailure ctx "stall-cancelled.a_prefix_missing"
  IO.FS.writeFile (ctx.syncDir ++ "/sca-b-start") "start\n"
  let bComplete ← waitForPath (ctx.syncDir ++ "/sca-peer-b-complete") 2000
  expect ctx "stall-cancelled.b_wire_complete" bComplete
  let bRecorded ← waitForCondition (do
      let current ← records.get
      pure (current.any fun record =>
        record.observation.requestedModel == "deepseek-chat")) 600
  expect ctx "stall-cancelled.b_recorded_before_a_cancel" bRecorded
  match ← readPeerCapture (ctx.syncDir ++ "/sca-peer-b-capture") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "stall_cancelled_b_terminal_chunk" (toString parsed.terminalChunk)
      assertStreamSuccess ctx "stall-cancelled.b" parsed streamFixture
        (expectedRequestId? := some bRequestId)
  | none => recordFailure ctx "stall-cancelled.b_capture_missing"
  let recordsHeld ← records.get
  expectNat ctx "stall-cancelled.records_before_a_cancel" 1 recordsHeld.size
  expect ctx "stall-cancelled.a_record_absent_before_cancel"
    (!(recordsHeld.any fun record =>
        record.observation.requestedModel == "deepseek-reasoner"))
  expect ctx "stall-cancelled.record_detector_control_sees_b"
    (recordsHeld.any fun record =>
      record.observation.requestedModel == "deepseek-chat" &&
        record.observation.outcome == .success && record.upstreamCompleted &&
        record.delivery == .delivered)
  expectNat ctx "stall-cancelled.request_count_before_cancel" (before.2 + 2)
    (← stubRequestCount ctx)
  expectNat ctx "stall-cancelled.lookup_count_before_cancel" (before.1 + 2)
    (← ctx.lookups.get)
  checkUpstreamRequest ctx "stall-cancelled.a_request" (before.2 + 1)
    reasonerBody "text/event-stream"
  checkUpstreamRequest ctx "stall-cancelled.b_request" (before.2 + 2)
    chatBody "text/event-stream"
  IO.FS.writeFile (ctx.syncDir ++ "/sca-a-close") "close\n"
  let aClosed ← waitForPath (ctx.syncDir ++ "/sca-peer-a-closed") 800
  expect ctx "stall-cancelled.a_peer_closed" aClosed
  let upstreamClosed ← waitForStubField ctx (before.2 + 1) "peer_closed" "true" 800
  expect ctx "stall-cancelled.a_upstream_peer_closed" upstreamClosed
  let aRecorded ← waitForCondition (do
      let current ← records.get
      pure (current.any fun record =>
        record.observation.requestedModel == "deepseek-reasoner")) 800
  expect ctx "stall-cancelled.a_settled_after_cancel" aRecorded
  let peerExit ← child.wait
  expect ctx "stall-cancelled.peer_exit_zero" (peerExit == 0)
  IO.sleep 120
  let finalRecords ← records.get
  expectNat ctx "stall-cancelled.final_record_count" 2 finalRecords.size
  let aRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-reasoner"
  let bRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-chat"
  expectNat ctx "stall-cancelled.a_record_count" 1 aRecords.size
  expectNat ctx "stall-cancelled.b_record_count" 1 bRecords.size
  match aRecords.toList, bRecords.toList with
  | [aRecord], [bRecord] =>
      expect ctx "stall-cancelled.a_final_cancelled_closed_early"
        (aRecord.observation.outcome == .cancelled &&
          aRecord.delivery == .closedEarly && !aRecord.upstreamCompleted)
      expect ctx "stall-cancelled.b_final_delivered_success"
        (bRecord.observation.outcome == .success && bRecord.upstreamCompleted &&
          bRecord.delivery == .delivered &&
          bRecord.observation.usage.availability == .complete &&
          bRecord.observation.usage.input == .known 11 &&
          bRecord.observation.usage.output == .known 7 &&
          bRecord.observation.usage.totalReported == .known 18)
      expect ctx "stall-cancelled.ab_distinct_exchange_ids"
        (aRecord.exchangeId != bRecord.exchangeId)
  | _, _ => recordFailure ctx "stall-cancelled.ab_record_shape"
  expectEq ctx "stall-cancelled.a_upstream_stub_ended" "false"
    (← stubField ctx (before.2 + 1) "stub_ended")
  expectEq ctx "stall-cancelled.b_upstream_peer_closed" "false"
    (← stubField ctx (before.2 + 2) "peer_closed")
  expectEq ctx "stall-cancelled.b_upstream_stub_ended" "true"
    (← stubField ctx (before.2 + 2) "stub_ended")
  expectNat ctx "stall-cancelled.final_request_count" (before.2 + 2)
    (← stubRequestCount ctx)
  expectNat ctx "stall-cancelled.final_lookup_count" (before.1 + 2)
    (← ctx.lookups.get)
  expectNat ctx "stall-cancelled.final_in_flight" 0
    (← Exchange.Runner.inFlightCount server.runner)
  expectNat ctx "stall-cancelled.final_active" 0
    (← Exchange.Runner.activeExchangeCount server.runner)
  checkStallControlExchange ctx port "stall-cancelled" records chatBody
    streamFixture 3
  expectNat ctx "stall-cancelled.final_active_after_control" 0
    (← Exchange.Runner.activeExchangeCount server.runner)
  let stopped ← try
      server.stop
    catch error =>
      recordFailure ctx s!"stall-cancelled.server_stop: {error}"
      pure (.ok ())
  match stopped with
  | .ok () => pure ()
  | .error error => recordFailure ctx s!"stall-cancelled.server_outcome: {error}"

private def scenarioStreamLateClaim (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let offset ← IO.mkRef (0 : Nat)
  let step ← IO.mkRef (1000000000 : Nat)
  let base := ctx.clock
  let jumping : LeanIn.Runtime.Clock := {
    base with
    now := do
      let increment ← step.get
      offset.modify fun current => current + increment
      let currentOffset ← offset.get
      let live ← base.now
      pure (live + currentOffset)
  }
  let config ← makeConfigWith ctx {
    exchangeDeadlineMs := 600000
    maxInFlight := 1
    maxPendingHandoffs := 1
    handoffDeadlineMs := 100
    clock := some jumping
    onExchange := some (fun record => records.modify fun current => current.push record) }
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  setScenario ctx "stream-late-claim"
  let body ← bodyFixture ctx "stream_true.json"
  let before ← snapshot ctx
  let request := rawRequestAtPort ctx port body
  match ← tcpExchangeRawBounded port request 4000 with
  | none =>
      recordFailure ctx "stream-late-claim.settle_timeout"
  | some (.error detail) =>
      recordFailure ctx s!"stream-late-claim.transport: {detail}"
  | some (.ok bytes) =>
      let response := parseStreamResponse bytes
      emit "stream_late_claim_status" (toString response.status)
      emit "stream_late_claim_terminal_chunk" (toString response.terminalChunk)
      emit "stream_late_claim_decoded_size" (toString response.decoded.size)
      expectNat ctx "stream-late-claim.status" 200 response.status
      expect ctx "stream-late-claim.head_present" response.headPresent
      expect ctx "stream-late-claim.chunked"
        (containsSubstr response.transferEncoding "chunked")
      expect ctx "stream-late-claim.decoded_empty" response.decoded.isEmpty
      expect ctx "stream-late-claim.no_terminal_chunk" (!response.terminalChunk)
      expect ctx "stream-late-claim.incomplete" (!response.complete)
  let observed ← waitForCondition (do pure ((← records.get).size >= 1)) 600
  expect ctx "stream-late-claim.record_observed" observed
  let currentRecords ← records.get
  expectNat ctx "stream-late-claim.record_count" 1 currentRecords.size
  match currentRecords.toList with
  | record :: _ =>
      emit "stream_late_claim_record"
        (deliveryOutcomeText record.delivery ++ ":" ++
          observationOutcomeText record.observation.outcome)
      expect ctx "stream-late-claim.delivery_notRun" (record.delivery == .notRun)
      expect ctx "stream-late-claim.observation_cancelled"
        (record.observation.outcome == .cancelled)
      expect ctx "stream-late-claim.upstream_not_completed" (!record.upstreamCompleted)
      expect ctx "stream-late-claim.usage_unknown"
        (record.observation.usage.availability == .unknown)
  | [] => recordFailure ctx "stream-late-claim.record_missing"
  expectNat ctx "stream-late-claim.credential_lookup_count" (before.1 + 1)
    (← ctx.lookups.get)
  expectNat ctx "stream-late-claim.upstream_request_count" (before.2 + 1)
    (← stubRequestCount ctx)
  step.set 0
  setScenario ctx "stream-success"
  let fixture ← bodyFixture ctx "responses/stream_success.sse"
  let secondResponse ← sendStreamRawAtPort ctx port
    (rawRequestAtPort ctx port body)
  assertStreamSuccess ctx "stream-late-claim.subsequent" secondResponse fixture
    (expectedRequestId? := some "synthetic-request-id-stream")
  let secondRecorded ← waitForCondition (do pure ((← records.get).size >= 2)) 200
  expect ctx "stream-late-claim.subsequent_recorded" secondRecorded
  expectNat ctx "stream-late-claim.final_record_count" 2 (← records.get).size
  expectNat ctx "stream-late-claim.final_upstream_requests" (before.2 + 2)
    (← stubRequestCount ctx)
  expectNat ctx "stream-late-claim.final_credential_lookups" (before.1 + 2)
    (← ctx.lookups.get)
  let stopped ← try
      server.stop
    catch error =>
      recordFailure ctx s!"stream-late-claim.server_stop: {error}"
      pure (.ok ())
  match stopped with
  | .ok () => pure ()
  | .error error => recordFailure ctx s!"stream-late-claim.server_outcome: {error}"

private def scenarioStreamPendingLimit (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let scenarioStartRecords ← ctx.records.get
  let limit : Nat := 64
  let fixture ← bodyFixture ctx "responses/stream_limit_pending.sse"
  let validPrefix := fixture.extract 0 (fixture.size - 1)
  let siblingFixture ← bodyFixture ctx "responses/stream_limit_sibling.sse"
  let body ← bodyFixture ctx "stream_true.json"
  let control := Llm.DeepSeek.observeChunkProgress
    { maxPendingEventBytes := 4 } Llm.DeepSeek.observeStart "data: x".toUTF8
  expect ctx "stream-pending-limit.breach_detector_control"
    (control.breach == some (.pendingEventBytes 5 4))
  expectNat ctx "stream-pending-limit.breach_detector_control_prefix" 4
    control.acceptedBytes
  withRoute ctx {
      exchangeDeadlineMs := 5000
      maxInFlight := 1
      streamLimits := { maxPendingEventBytes := limit, maxResponseBytes := some 1024 } }
      fun port => do
    let rows : List (String × String × Bool) := [
      ("single", "stream-limit-single", false),
      ("crossing", "stream-limit-crossing", true)]
    for (row, scenario, crossing) in rows do
      removeIfExists (ctx.syncDir ++ "/limit-crossing-release")
      setScenario ctx scenario
      let before ← snapshot ctx
      let beforeRecords ← ctx.records.get
      let request := rawRequestAtPort ctx port body
      let response ←
        if crossing then
          match ← tcpIncrementalRawBounded port request
              (fun decoded => decoded == validPrefix)
              (IO.FS.writeFile (ctx.syncDir ++ "/limit-crossing-release") "go\n")
              false 4000 with
          | some (.ok bytes) => pure (parseStreamResponse bytes)
          | some (.error detail) =>
              recordFailure ctx s!"stream-pending-limit.{row}.transport: {detail}"
              pure {}
          | none =>
              recordFailure ctx s!"stream-pending-limit.{row}.settle_timeout"
              pure {}
        else
          match ← tcpExchangeRawBounded port request 4000 with
          | some (.ok bytes) => pure (parseStreamResponse bytes)
          | some (.error detail) =>
              recordFailure ctx s!"stream-pending-limit.{row}.transport: {detail}"
              pure {}
          | none =>
              recordFailure ctx s!"stream-pending-limit.{row}.settle_timeout"
              pure {}
      let label := "stream-pending-limit." ++ row
      expect ctx (label ++ ".head_present") response.headPresent
      expectNat ctx (label ++ ".status") 200 response.status
      expect ctx (label ++ ".chunked")
        (containsSubstr response.transferEncoding "chunked")
      expect ctx (label ++ ".prefix_only") (response.decoded == validPrefix)
      expectNat ctx (label ++ ".decoded_size") validPrefix.size response.decoded.size
      expect ctx (label ++ ".no_terminal_chunk") (!response.terminalChunk)
      expect ctx (label ++ ".incomplete") (!response.complete)
      expectDispatched ctx label before
      checkUpstreamRequest ctx label (before.2 + 1) body "text/event-stream"
      let observed ← waitForCondition
        (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 400
      expect ctx (label ++ ".record_observed") observed
      let afterRecords ← ctx.records.get
      expectNat ctx (label ++ ".record_count_delta") 1
        (afterRecords.size - beforeRecords.size)
      match afterRecords.toList.reverse with
      | record :: _ =>
          let breach := Llm.Limits.LimitBreach.pendingEventBytes (limit + 1) limit
          expect ctx (label ++ ".observation_limit_breach")
            (record.observation.outcome == .limitBreach breach)
          expect ctx (label ++ ".delivery_limit_breach")
            (record.delivery == Delivery.DeliveryOutcome.limitBreach breach)
          expect ctx (label ++ ".upstream_not_completed") (!record.upstreamCompleted)
          expectNat ctx (label ++ ".observation_response_bytes") validPrefix.size
            record.observation.responseBytes
          expectNat ctx (label ++ ".sse_events") 1 record.observation.sseEvents
          expect ctx (label ++ ".usage_partial")
            (record.observation.usage.availability == .partial)
          expect ctx (label ++ ".usage_input_known")
            (record.observation.usage.input == .known 11)
          expect ctx (label ++ ".usage_output_known")
            (record.observation.usage.output == .known 7)
          expect ctx (label ++ ".usage_total_missing")
            (record.observation.usage.totalReported == .missing)
      | [] => recordFailure ctx (label ++ ".record_missing")
    setScenario ctx "stream-limit-sibling"
    let before ← snapshot ctx
    let beforeRecords ← ctx.records.get
    let sibling ← sendStreamRawAtPort ctx port (rawRequestAtPort ctx port body)
    assertStreamSuccess ctx "stream-pending-limit.sibling" sibling siblingFixture
      (expectedRequestId? := some "synthetic-request-id-limit-sibling")
    expectDispatched ctx "stream-pending-limit.sibling" before
    checkUpstreamRequest ctx "stream-pending-limit.sibling" (before.2 + 1) body
      "text/event-stream"
    let siblingRecorded ← waitForCondition
      (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 400
    expect ctx "stream-pending-limit.sibling_recorded" siblingRecorded
    let finalRecords ← ctx.records.get
    expectNat ctx "stream-pending-limit.sibling_record_delta" 1
      (finalRecords.size - beforeRecords.size)
    match finalRecords.toList.reverse with
    | record :: _ =>
        expect ctx "stream-pending-limit.sibling_observation_success"
          (record.observation.outcome == .success)
        expect ctx "stream-pending-limit.sibling_delivery_delivered"
          (record.delivery == .delivered)
        expect ctx "stream-pending-limit.sibling_upstream_completed"
          record.upstreamCompleted
        expect ctx "stream-pending-limit.sibling_permit_and_terminal"
          (sibling.terminalChunk && sibling.decoded == siblingFixture)
    | [] => recordFailure ctx "stream-pending-limit.sibling_record_missing"
    let limitRecords :=
      (finalRecords.toList.drop scenarioStartRecords.size).filter fun record =>
        match record.delivery with
        | .limitBreach (.pendingEventBytes _ _) => true
        | _ => false
    expectNat ctx "stream-pending-limit.limit_breach_records_retained" 2
      limitRecords.length

private def scenarioStreamObservationPendingLimit (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let observationFixture ← bodyFixture ctx "responses/stream_limit_observation.sse"
  let expectedPrefix := observationFixture.extract 0 12
  let expectedFirst8 := observationFixture.extract 0 8
  let siblingFixture ← bodyFixture ctx "responses/stream_observation_sibling.sse"
  let body ← bodyFixture ctx "stream_true.json"
  expectNat ctx "stream-observation-pending-limit.fixture_size" 13
    observationFixture.size
  expect ctx "stream-observation-pending-limit.fixture_bytes"
    (observationFixture == "data: 1234567".toUTF8)
  expectNat ctx "stream-observation-pending-limit.sibling_fixture_size" 14
    siblingFixture.size
  expect ctx "stream-observation-pending-limit.sibling_fixture_bytes"
    (siblingFixture == "data: [DONE]\n\n".toUTF8)
  let pendingControl := Llm.DeepSeek.observeChunkProgress
    { maxResponseBytes := some 8, maxPendingEventBytes := 12 }
    Llm.DeepSeek.observeStart observationFixture
  expect ctx "stream-observation-pending-limit.breach_detector_control"
    (pendingControl.breach == some (.pendingEventBytes 13 12))
  expectNat ctx "stream-observation-pending-limit.breach_detector_control_prefix" 12
    pendingControl.acceptedBytes
  let pendingControlSnap := Llm.DeepSeek.observeEnd pendingControl.state
  expect ctx "stream-observation-pending-limit.breach_detector_control_truncated"
    pendingControlSnap.observationTruncated
  expectNat ctx "stream-observation-pending-limit.breach_detector_control_observed_bytes" 8
    pendingControlSnap.observedBytes
  let tieControl := Llm.DeepSeek.observeChunkProgress
    { maxResponseBytes := some 12, maxPendingEventBytes := 12 }
    Llm.DeepSeek.observeStart observationFixture
  expect ctx "stream-observation-pending-limit.tie_breach_control"
    (tieControl.breach == some (.pendingEventBytes 13 12))
  let tieControlSnap := Llm.DeepSeek.observeEnd tieControl.state
  expect ctx "stream-observation-pending-limit.tie_not_truncated_control"
    (!tieControlSnap.observationTruncated)
  expectNat ctx "stream-observation-pending-limit.tie_observed_bytes_control" 12
    tieControlSnap.observedBytes
  let terminalControl := parseStreamResponse
    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n".toUTF8
  expect ctx "stream-observation-pending-limit.terminal_chunk_detector_control"
    (terminalControl.headPresent && terminalControl.terminalChunk &&
      terminalControl.complete && terminalControl.decoded == "hello".toUTF8)
  let absentControl := parseStreamResponse
    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n".toUTF8
  expect ctx "stream-observation-pending-limit.terminal_chunk_absent_detector_control"
    (absentControl.headPresent && !absentControl.terminalChunk &&
      !absentControl.complete && absentControl.decoded == "hello".toUTF8)
  let rows : List (String × String × Option Nat × Nat × Bool) := [
    ("single", "stream-observation-pending-single", some 8, 8, true),
    ("split", "stream-observation-pending-split", some 8, 8, true),
    ("tie", "stream-observation-pending-tie", some 12, 12, false)]
  for (row, scenario, responseLimit, expectedResponseBytes, expectedTruncated) in rows do
    withRoute ctx {
        exchangeDeadlineMs := 5000
        maxInFlight := 1
        maxResponseBytes := 4096
        streamLimits := { maxResponseBytes := responseLimit, maxPendingEventBytes := 12 }
        onExchange := some (fun record =>
          records.modify fun current => current.push record) }
        fun port => do
      removeIfExists (ctx.syncDir ++ "/observe-pending-split-release")
      setScenario ctx scenario
      let before ← snapshot ctx
      let beforeRecords ← records.get
      let request := rawRequestAtPort ctx port body
      let response ←
        if scenario == "stream-observation-pending-split" then
          match ← tcpIncrementalRawBounded port request
              (fun decoded => decoded == expectedFirst8)
              (IO.FS.writeFile (ctx.syncDir ++ "/observe-pending-split-release") "go\n")
              false 4000 with
          | some (.ok bytes) => pure (parseStreamResponse bytes)
          | some (.error detail) =>
              recordFailure ctx
                s!"stream-observation-pending-limit.{row}.transport: {detail}"
              pure {}
          | none =>
              recordFailure ctx s!"stream-observation-pending-limit.{row}.settle_timeout"
              pure {}
        else
          match ← tcpExchangeRawBounded port request 4000 with
          | some (.ok bytes) => pure (parseStreamResponse bytes)
          | some (.error detail) =>
              recordFailure ctx
                s!"stream-observation-pending-limit.{row}.transport: {detail}"
              pure {}
          | none =>
              recordFailure ctx s!"stream-observation-pending-limit.{row}.settle_timeout"
              pure {}
      let label := "stream-observation-pending-limit." ++ row
      expect ctx (label ++ ".head_present") response.headPresent
      expectNat ctx (label ++ ".status") 200 response.status
      expect ctx (label ++ ".chunked")
        (containsSubstr response.transferEncoding "chunked")
      expect ctx (label ++ ".decoded_prefix_only") (response.decoded == expectedPrefix)
      expectNat ctx (label ++ ".decoded_size") 12 response.decoded.size
      expect ctx (label ++ ".no_terminal_chunk") (!response.terminalChunk)
      expect ctx (label ++ ".incomplete") (!response.complete)
      emit s!"stream_observation_pending_{row}_decoded_size"
        (toString response.decoded.size)
      emit s!"stream_observation_pending_{row}_terminal_chunk"
        (toString response.terminalChunk)
      expectDispatched ctx label before
      checkUpstreamRequest ctx label (before.2 + 1) body "text/event-stream"
      let observed ← waitForCondition
        (do pure ((← records.get).size >= beforeRecords.size + 1)) 400
      expect ctx (label ++ ".record_observed") observed
      let afterRecords ← records.get
      expectNat ctx (label ++ ".record_count_delta") 1
        (afterRecords.size - beforeRecords.size)
      match afterRecords.toList.reverse with
      | record :: _ =>
          let breach := Llm.Limits.LimitBreach.pendingEventBytes 13 12
          expect ctx (label ++ ".observation_limit_breach")
            (record.observation.outcome == .limitBreach breach)
          expect ctx (label ++ ".delivery_limit_breach")
            (record.delivery == Delivery.DeliveryOutcome.limitBreach breach)
          expect ctx (label ++ ".upstream_not_completed") (!record.upstreamCompleted)
          expectNat ctx (label ++ ".observation_response_bytes") expectedResponseBytes
            record.observation.responseBytes
          expect ctx (label ++ ".observation_truncated")
            (record.observation.observationTruncated == expectedTruncated)
          emit s!"stream_observation_pending_{row}_record"
            (deliveryOutcomeText record.delivery ++ ":" ++
              observationOutcomeText record.observation.outcome)
          emit s!"stream_observation_pending_{row}_response_bytes"
            (toString record.observation.responseBytes)
          emit s!"stream_observation_pending_{row}_truncated"
            (toString record.observation.observationTruncated)
          emit s!"stream_observation_pending_{row}_upstream_completed"
            (toString record.upstreamCompleted)
      | [] => recordFailure ctx (label ++ ".record_missing")
      let peerClosed ← waitForStubField ctx (before.2 + 1) "peer_closed" "true" 200
      expect ctx (label ++ ".upstream_peer_closed") peerClosed
      expectEq ctx (label ++ ".stub_never_ended") "false"
        (← stubField ctx (before.2 + 1) "stub_ended")
      emit s!"stream_observation_pending_{row}_peer_closed" (toString peerClosed)
      setScenario ctx "stream-observation-pending-sibling"
      let siblingBefore ← snapshot ctx
      let siblingRecords ← records.get
      let sibling ← sendStreamRawAtPort ctx port (rawRequestAtPort ctx port body)
      assertStreamSuccess ctx (label ++ ".sibling") sibling siblingFixture
        (expectedRequestId? := some "synthetic-request-id-observation-sibling")
      expectDispatched ctx (label ++ ".sibling") siblingBefore
      checkUpstreamRequest ctx (label ++ ".sibling") (siblingBefore.2 + 1) body
        "text/event-stream"
      let siblingRecorded ← waitForCondition
        (do pure ((← records.get).size >= siblingRecords.size + 1)) 400
      expect ctx (label ++ ".sibling_recorded") siblingRecorded
      let finalRecords ← records.get
      expectNat ctx (label ++ ".sibling_record_delta") 1
        (finalRecords.size - siblingRecords.size)
      match finalRecords.toList.reverse with
      | record :: _ =>
          expect ctx (label ++ ".sibling_observation_success")
            (record.observation.outcome == .success)
          expect ctx (label ++ ".sibling_delivery_delivered")
            (record.delivery == .delivered)
          expect ctx (label ++ ".sibling_upstream_completed")
            record.upstreamCompleted
          expect ctx (label ++ ".sibling_observation_truncated")
            record.observation.observationTruncated
          expectNat ctx (label ++ ".sibling_response_bytes") expectedResponseBytes
            record.observation.responseBytes
          expectNat ctx (label ++ ".sibling_sse_events") 0
            record.observation.sseEvents
          expect ctx (label ++ ".sibling_usage_unknown")
            (record.observation.usage.availability == .unknown)
          emit s!"stream_observation_pending_{row}_sibling_record"
            (deliveryOutcomeText record.delivery ++ ":" ++
              observationOutcomeText record.observation.outcome)
          emit s!"stream_observation_pending_{row}_sibling_truncated"
            (toString record.observation.observationTruncated)
          emit s!"stream_observation_pending_{row}_sibling_upstream_completed"
            (toString record.upstreamCompleted)
          emit s!"stream_observation_pending_{row}_sibling_response_bytes"
            (toString record.observation.responseBytes)
          emit s!"stream_observation_pending_{row}_sibling_sse_events"
            (toString record.observation.sseEvents)
          emit s!"stream_observation_pending_{row}_sibling_decoded_size"
            (toString sibling.decoded.size)
          emit s!"stream_observation_pending_{row}_sibling_terminal_chunk"
            (toString sibling.terminalChunk)
      | [] => recordFailure ctx (label ++ ".sibling_record_missing")

private def scenarioStreamObservationEofUnverified (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let fixture ← bodyFixture ctx "responses/stream_no_completion.sse"
  let successFixture ← bodyFixture ctx "responses/stream_success.sse"
  let body ← bodyFixture ctx "stream_true.json"
  expect ctx "stream-observation-eof-unverified.fixture_size_above_budget"
    (fixture.size > 8)
  expect ctx "stream-observation-eof-unverified.done_marker_absent"
    (!decodedContainsAscii "[DONE]" fixture)
  expect ctx "stream-observation-eof-unverified.done_marker_detector_control"
    (decodedContainsAscii "[DONE]" successFixture)
  withRoute ctx {
      exchangeDeadlineMs := 5000
      maxInFlight := 1
      maxResponseBytes := 1048576
      streamLimits := { maxResponseBytes := some 8, maxPendingEventBytes := 1048576 }
      onExchange := some (fun record =>
        records.modify fun current => current.push record) }
      fun port => do
    setScenario ctx "stream-observation-eof-unverified"
    let before ← snapshot ctx
    let beforeRecords ← records.get
    let request := rawRequestAtPort ctx port body
    let response ←
      match ← tcpExchangeRawBounded port request 4000 with
      | some (.ok bytes) => pure (parseStreamResponse bytes)
      | some (.error detail) =>
          recordFailure ctx s!"stream-observation-eof-unverified.transport: {detail}"
          pure {}
      | none =>
          recordFailure ctx "stream-observation-eof-unverified.settle_timeout"
          pure {}
    let label := "stream-observation-eof-unverified"
    expect ctx (label ++ ".head_present") response.headPresent
    expectNat ctx (label ++ ".status") 200 response.status
    expect ctx (label ++ ".chunked")
      (containsSubstr response.transferEncoding "chunked")
    expect ctx (label ++ ".decoded_bytes_equal_stub_sent") (response.decoded == fixture)
    expectNat ctx (label ++ ".decoded_size") fixture.size response.decoded.size
    expect ctx (label ++ ".no_terminal_chunk") (!response.terminalChunk)
    expect ctx (label ++ ".incomplete") (!response.complete)
    expectDispatched ctx label before
    checkUpstreamRequest ctx label (before.2 + 1) body "text/event-stream"
    let observed ← waitForCondition
      (do pure ((← records.get).size >= beforeRecords.size + 1)) 400
    expect ctx (label ++ ".record_observed") observed
    let afterRecords ← records.get
    expectNat ctx (label ++ ".record_count_delta") 1
      (afterRecords.size - beforeRecords.size)
    match afterRecords.toList.reverse with
    | record :: _ =>
        expect ctx (label ++ ".observation_truncated_outcome")
          (record.observation.outcome == .truncated)
        expect ctx (label ++ ".observation_truncated_flag")
          record.observation.observationTruncated
        expect ctx (label ++ ".upstream_not_completed") (!record.upstreamCompleted)
        expect ctx (label ++ ".delivery_failed")
          (record.delivery == Delivery.DeliveryOutcome.failed)
        expectNat ctx (label ++ ".observation_response_bytes") 8
          record.observation.responseBytes
        emit "stream_observation_eof_unverified_record"
          (deliveryOutcomeText record.delivery ++ ":" ++
            observationOutcomeText record.observation.outcome)
        emit "stream_observation_eof_unverified_truncated"
          (toString record.observation.observationTruncated)
        emit "stream_observation_eof_unverified_upstream_completed"
          (toString record.upstreamCompleted)
        emit "stream_observation_eof_unverified_decoded_size"
          (toString response.decoded.size)
    | [] => recordFailure ctx (label ++ ".record_missing")
    IO.sleep 60
    let settledRecords ← records.get
    expectNat ctx (label ++ ".record_count_after_settle")
      (beforeRecords.size + 1) settledRecords.size
    expectNat ctx (label ++ ".credential_lookup_count_after_settle")
      (before.1 + 1) (← ctx.lookups.get)
    expectNat ctx (label ++ ".upstream_request_count_after_settle")
      (before.2 + 1) (← stubRequestCount ctx)

private def scenarioStreamResponseBound (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let bound : Nat := 588
  let fixture ← bodyFixture ctx "responses/stream_success.sse"
  let body ← bodyFixture ctx "stream_true.json"
  expect ctx "stream-response-bound.done_marker_present"
    (decodedContainsAscii "[DONE]" fixture)
  expect ctx "stream-response-bound.done_marker_after_bound"
    (!decodedContainsAscii "[DONE]" (fixture.extract 0 bound))
  let controlSnap :=
    Llm.DeepSeek.observeEnd
      (Llm.DeepSeek.observeChunk
        { maxPendingEventBytes := 1048576, maxResponseBytes := some bound }
        Llm.DeepSeek.observeStart fixture)
  expect ctx "stream-response-bound.observation_truncated_control"
    controlSnap.observationTruncated
  expect ctx "stream-response-bound.hard_breach_absent_control"
    (controlSnap.breach == none)
  expect ctx "stream-response-bound.verified_done_control" controlSnap.done
  expect ctx "stream-response-bound.classify_success_control"
    (Llm.DeepSeek.classifyCleanEnd controlSnap == .success)
  expectNat ctx "stream-response-bound.observed_bytes_control" bound
    controlSnap.observedBytes
  expectNat ctx "stream-response-bound.event_count_control" 2 controlSnap.eventCount
  expect ctx "stream-response-bound.usage_partial_control"
    (controlSnap.usage.availability == .partial &&
      controlSnap.usage.input == .known 11 &&
      controlSnap.usage.output == .known 7 &&
      controlSnap.usage.totalReported == .known 18)
  withRoute ctx {
      exchangeDeadlineMs := 5000
      maxInFlight := 1
      streamLimits := { maxPendingEventBytes := 1048576, maxResponseBytes := some bound } }
      fun port => do
    for row in ["first", "second"] do
      setScenario ctx "stream-success"
      let before ← snapshot ctx
      let beforeRecords ← ctx.records.get
      let response ← sendStreamRawAtPort ctx port (rawRequestAtPort ctx port body)
      let label := "stream-response-bound." ++ row
      assertStreamSuccess ctx label response fixture
        (expectedRequestId? := some "synthetic-request-id-stream")
      expect ctx (label ++ ".full_bytes_delivered") (response.decoded == fixture)
      expectDispatched ctx label before
      checkUpstreamRequest ctx label (before.2 + 1) body "text/event-stream"
      let observed ← waitForCondition
        (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 400
      expect ctx (label ++ ".record_observed") observed
      let afterRecords ← ctx.records.get
      expectNat ctx (label ++ ".record_count_delta") 1
        (afterRecords.size - beforeRecords.size)
      match afterRecords.toList.reverse with
      | record :: _ =>
          expect ctx (label ++ ".observation_success")
            (record.observation.outcome == .success)
          expect ctx (label ++ ".observation_truncated")
            record.observation.observationTruncated
          expect ctx (label ++ ".delivery_delivered")
            (record.delivery == .delivered)
          expect ctx (label ++ ".upstream_completed")
            record.upstreamCompleted
          expectNat ctx (label ++ ".observation_response_bytes") bound
            record.observation.responseBytes
          expectNat ctx (label ++ ".sse_events") 2 record.observation.sseEvents
          expect ctx (label ++ ".usage_partial")
            (record.observation.usage.availability == .partial)
          expect ctx (label ++ ".usage_input_known")
            (record.observation.usage.input == .known 11)
          expect ctx (label ++ ".usage_output_known")
            (record.observation.usage.output == .known 7)
          expect ctx (label ++ ".usage_total_known")
            (record.observation.usage.totalReported == .known 18)
          emit s!"stream_response_bound_{row}_record"
            (deliveryOutcomeText record.delivery ++ ":" ++
              observationOutcomeText record.observation.outcome)
          emit s!"stream_response_bound_{row}_truncated"
            (toString record.observation.observationTruncated)
          emit s!"stream_response_bound_{row}_upstream_completed"
            (toString record.upstreamCompleted)
          emit s!"stream_response_bound_{row}_response_bytes"
            (toString record.observation.responseBytes)
      | [] => recordFailure ctx (label ++ ".record_missing")

private def rawOpenAIRequestAtPort (_ctx : CheckState) (port : Nat) (body : ByteArray) :
    ByteArray :=
  buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1" (defaultHeadersAtPort port body)
    body

private def checkOpenAIStreamUpstreamRequest (ctx : CheckState) (label : String)
    (number : Nat) (fixtureBytes : ByteArray) : IO Unit :=
  checkUpstreamRequest ctx label number fixtureBytes "text/event-stream"
    "/v1/chat/completions" ("Bearer " ++ openAIProviderSecret)

private def expectOpenAIProviderErrorSanitised (ctx : CheckState) (label : String)
    (response : ParsedResponse) : IO Unit := do
  let responseText := (String.fromUTF8? response.body).getD ""
  let providerErrorText ← readFixtureText ctx "responses/openai_provider_error.json"
  expect ctx (label ++ ".openai_provider_marker_detector_control")
    (containsSubstr providerErrorText "provider-secret-marker")
  expect ctx (label ++ ".openai_provider_marker_absent")
    (!containsSubstr responseText "provider-secret-marker")
  expect ctx (label ++ ".openai_provider_url_absent")
    (!containsSubstr responseText "provider.invalid")
  expect ctx (label ++ ".openai_provider_account_absent")
    (!containsSubstr responseText "account-9876")
  expectOpenAIProviderSecretAbsent ctx label response.body

private def assertOpenAIStreamSuccess (ctx : CheckState) (label : String)
    (response : StreamParsedResponse) (expectedBody : ByteArray)
    (expectedRequestId? : Option String := none) : IO Unit := do
  assertStreamSuccess ctx label response expectedBody
    (expectedRequestId? := expectedRequestId?)
  expectOpenAIProviderSecretAbsent ctx label response.decoded

private def assertOpenAIStreamError (ctx : CheckState) (label : String)
    (response : ParsedResponse) (status : Nat) (code : String) (errorType : String)
    (param : Option String := none) : IO Unit := do
  assertStreamError ctx label response status code errorType param
  expectOpenAIProviderErrorSanitised ctx label response

private def assertOpenAIStreamFiniteError (ctx : CheckState) (label : String)
    (response : ParsedResponse) (status : Nat) (code : String) (errorType : String) :
    IO Unit := do
  assertError ctx label response status code errorType none
  expectNat ctx (label ++ ".transfer_encoding_absent_count") 0
    (headerValues response "Transfer-Encoding").length
  expectOpenAIProviderErrorSanitised ctx label response

private def scenarioOpenAIStreamParity (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  setScenario ctx "openai-stream-success"
  let body ← bodyFixture ctx "openai_stream_chat.json"
  let fixture ← bodyFixture ctx "responses/openai_stream_success.sse"
  let fixtureText := (String.fromUTF8? fixture).getD ""
  expect ctx "openai-stream-parity.fixture_comment_present"
    (containsSubstr fixtureText ": synthetic openai stream comment")
  expect ctx "openai-stream-parity.fixture_done_present"
    (containsSubstr fixtureText "data: [DONE]")
  let before ← snapshotProviders ctx
  let response ← sendStreamRaw ctx
    (buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
      (defaultHeaders ctx body) body)
  assertOpenAIStreamSuccess ctx "openai-stream-parity" response fixture
    (expectedRequestId? := some "synthetic-openai-request-id-stream")
  expectDispatchedOpenAI ctx "openai-stream-parity" before
  checkOpenAIStreamUpstreamRequest ctx "openai-stream-parity"
    (before.upstreamRequests + 1) body
  let syntheticChunked :=
    ("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ++
      "Transfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n").toUTF8
  let chunkedControl := parseStreamResponse syntheticChunked
  expect ctx "openai-stream-parity.terminal_chunk_detector_control"
    chunkedControl.terminalChunk
  expect ctx "openai-stream-parity.chunked_body_detector_control"
    (chunkedControl.decoded == "hello".toUTF8)
  let headOnly :=
    ("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ++
      "Transfer-Encoding: chunked\r\n\r\n").toUTF8
  expect ctx "openai-stream-parity.terminal_chunk_detector_negative_control"
    (!(parseStreamResponse headOnly).terminalChunk)

private def scenarioOpenAIStreamToolUsage (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  setScenario ctx "openai-stream-tool-fragments"
  let body ← bodyFixture ctx "openai_stream_chat.json"
  let fixture ← bodyFixture ctx "responses/openai_stream_tool_usage.sse"
  let before ← snapshotProviders ctx
  let beforeRecords ← ctx.records.get
  let response ← sendStreamRaw ctx
    (buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
      (defaultHeaders ctx body) body)
  assertOpenAIStreamSuccess ctx "openai-stream-tool-usage" response fixture
  expectDispatchedOpenAI ctx "openai-stream-tool-usage" before
  checkOpenAIStreamUpstreamRequest ctx "openai-stream-tool-usage"
    (before.upstreamRequests + 1) body
  let observed ← waitForCondition
    (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 1000
  expect ctx "openai-stream-tool-usage.record_observed" observed
  let after ← ctx.records.get
  expectNat ctx "openai-stream-tool-usage.record_count_delta" 1
    (after.size - beforeRecords.size)
  if after.size > beforeRecords.size then
    match after.toList.reverse with
    | record :: _ =>
        expect ctx "openai-stream-tool-usage.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-stream-tool-usage.record_model"
          (record.observation.observedModel == some "gpt-synthetic-gateway")
        expect ctx "openai-stream-tool-usage.record_success"
          (record.observation.outcome == .success)
        expect ctx "openai-stream-tool-usage.record_upstream_completed"
          record.upstreamCompleted
        expect ctx "openai-stream-tool-usage.record_delivery_delivered"
          (record.delivery == .delivered)
        expectNat ctx "openai-stream-tool-usage.sse_events" 4
          record.observation.sseEvents
        expect ctx "openai-stream-tool-usage.usage_complete"
          (record.observation.usage.availability == .complete)
        expect ctx "openai-stream-tool-usage.usage_input_known"
          (record.observation.usage.input == .known 9)
        expect ctx "openai-stream-tool-usage.usage_output_known"
          (record.observation.usage.output == .known 4)
        expect ctx "openai-stream-tool-usage.usage_total_known"
          (record.observation.usage.totalReported == .known 13)
        expect ctx "openai-stream-tool-usage.usage_cache_missing"
          (record.observation.usage.cacheRead == .missing)
        expect ctx "openai-stream-tool-usage.usage_reasoning_missing"
          (record.observation.usage.reasoning == .missing)
    | [] => recordFailure ctx "openai-stream-tool-usage.record_missing"
  else
    recordFailure ctx "openai-stream-tool-usage.record_missing"

private def scenarioOpenAIStreamNoCompletion (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let fixture ← bodyFixture ctx "responses/openai_stream_no_completion.sse"
  let successFixture ← bodyFixture ctx "responses/openai_stream_success.sse"
  let body ← bodyFixture ctx "openai_stream_chat.json"
  expect ctx "openai-stream-no-completion.done_marker_absent"
    (!containsSubstr ((String.fromUTF8? fixture).getD "") "data: [DONE]")
  expect ctx "openai-stream-no-completion.done_marker_detector_control"
    (containsSubstr ((String.fromUTF8? successFixture).getD "") "data: [DONE]")
  setScenario ctx "openai-stream-no-completion"
  let before ← snapshotProviders ctx
  let beforeRecords ← ctx.records.get
  let response ← sendStreamRaw ctx
    (buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
      (defaultHeaders ctx body) body)
  let label := "openai-stream-no-completion"
  expect ctx (label ++ ".head_present") response.headPresent
  expectNat ctx (label ++ ".status") 200 response.status
  expect ctx (label ++ ".chunked")
    (containsSubstr response.transferEncoding "chunked")
  expect ctx (label ++ ".decoded_bytes_equal_stub_sent") (response.decoded == fixture)
  expect ctx (label ++ ".no_terminal_chunk") (!response.terminalChunk)
  expect ctx (label ++ ".incomplete") (!response.complete)
  expectOpenAIProviderSecretAbsent ctx label response.decoded
  expectDispatchedOpenAI ctx label before
  checkOpenAIStreamUpstreamRequest ctx label (before.upstreamRequests + 1) body
  let observed ← waitForCondition
    (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 1000
  expect ctx (label ++ ".record_observed") observed
  let after ← ctx.records.get
  expectNat ctx (label ++ ".record_count_delta") 1 (after.size - beforeRecords.size)
  match after.toList.reverse with
  | record :: _ =>
      expect ctx (label ++ ".record_provider")
        (record.observation.provider == Llm.Deployment.ProviderId.openAI)
      expect ctx (label ++ ".record_truncated_outcome")
        (record.observation.outcome == .truncated)
      expect ctx (label ++ ".record_observation_not_truncated")
        (!record.observation.observationTruncated)
      expect ctx (label ++ ".upstream_not_completed") (!record.upstreamCompleted)
      expect ctx (label ++ ".delivery_failed")
        (record.delivery == Delivery.DeliveryOutcome.failed)
      expectNat ctx (label ++ ".observation_response_bytes") fixture.size
        record.observation.responseBytes
      expectNat ctx (label ++ ".sse_events") 2 record.observation.sseEvents
      expect ctx (label ++ ".usage_partial")
        (record.observation.usage.availability == .partial)
      expect ctx (label ++ ".usage_input_known")
        (record.observation.usage.input == .known 11)
      expect ctx (label ++ ".usage_output_known")
        (record.observation.usage.output == .known 7)
      expect ctx (label ++ ".usage_total_known")
        (record.observation.usage.totalReported == .known 18)
  | [] => recordFailure ctx (label ++ ".record_missing")

private def scenarioOpenAIStreamPendingLimit (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let limit : Nat := 64
  let fixture ← bodyFixture ctx "responses/openai_stream_limit_pending.sse"
  let validPrefix := fixture.extract 0 (fixture.size - 1)
  let body ← bodyFixture ctx "openai_stream_chat.json"
  expectNat ctx "openai-stream-pending-limit.fixture_size" 125 fixture.size
  let smallControl := Llm.OpenAI.observeChunkProgress
    { maxPendingEventBytes := 4 } Llm.OpenAI.observeStart "data: x".toUTF8
  expect ctx "openai-stream-pending-limit.breach_detector_control"
    (smallControl.breach == some (.pendingEventBytes 5 4))
  expectNat ctx "openai-stream-pending-limit.breach_detector_control_prefix" 4
    smallControl.acceptedBytes
  let fullControl := Llm.OpenAI.observeChunkProgress
    { maxPendingEventBytes := limit } Llm.OpenAI.observeStart fixture
  expect ctx "openai-stream-pending-limit.full_breach_control"
    (fullControl.breach == some (.pendingEventBytes (limit + 1) limit))
  expectNat ctx "openai-stream-pending-limit.full_breach_prefix_control"
    validPrefix.size fullControl.acceptedBytes
  let controlSnap := Llm.OpenAI.observeEnd fullControl.state
  expect ctx "openai-stream-pending-limit.usage_partial_control"
    (controlSnap.usage.availability == .partial &&
      controlSnap.usage.input == .known 14 &&
      controlSnap.usage.output == .known 6 &&
      controlSnap.usage.totalReported == .missing)
  withRoute ctx {
      exchangeDeadlineMs := 5000
      maxInFlight := 1
      streamLimits := { maxPendingEventBytes := limit, maxResponseBytes := some 1024 } }
      fun port => do
    let rows : List (String × String × Bool) := [
      ("single", "openai-stream-limit-single", false),
      ("crossing", "openai-stream-limit-crossing", true)]
    for (row, scenario, crossing) in rows do
      removeIfExists (ctx.syncDir ++ "/openai-limit-crossing-release")
      setScenario ctx scenario
      let before ← snapshotProviders ctx
      let beforeRecords ← ctx.records.get
      let request := rawOpenAIRequestAtPort ctx port body
      let response ←
        if crossing then
          match ← tcpIncrementalRawBounded port request
              (fun decoded => decoded == validPrefix)
              (IO.FS.writeFile (ctx.syncDir ++ "/openai-limit-crossing-release") "go\n")
              false 4000 with
          | some (.ok bytes) => pure (parseStreamResponse bytes)
          | some (.error detail) =>
              recordFailure ctx s!"openai-stream-pending-limit.{row}.transport: {detail}"
              pure {}
          | none =>
              recordFailure ctx s!"openai-stream-pending-limit.{row}.settle_timeout"
              pure {}
        else
          match ← tcpExchangeRawBounded port request 4000 with
          | some (.ok bytes) => pure (parseStreamResponse bytes)
          | some (.error detail) =>
              recordFailure ctx s!"openai-stream-pending-limit.{row}.transport: {detail}"
              pure {}
          | none =>
              recordFailure ctx s!"openai-stream-pending-limit.{row}.settle_timeout"
              pure {}
      let label := "openai-stream-pending-limit." ++ row
      expect ctx (label ++ ".head_present") response.headPresent
      expectNat ctx (label ++ ".status") 200 response.status
      expect ctx (label ++ ".chunked")
        (containsSubstr response.transferEncoding "chunked")
      expect ctx (label ++ ".prefix_only") (response.decoded == validPrefix)
      expectNat ctx (label ++ ".decoded_size") validPrefix.size response.decoded.size
      expect ctx (label ++ ".no_terminal_chunk") (!response.terminalChunk)
      expect ctx (label ++ ".incomplete") (!response.complete)
      expectOpenAIProviderSecretAbsent ctx label response.decoded
      expectDispatchedOpenAI ctx label before
      checkOpenAIStreamUpstreamRequest ctx label (before.upstreamRequests + 1) body
      let observed ← waitForCondition
        (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 1000
      expect ctx (label ++ ".record_observed") observed
      let afterRecords ← ctx.records.get
      expectNat ctx (label ++ ".record_count_delta") 1
        (afterRecords.size - beforeRecords.size)
      match afterRecords.toList.reverse with
      | record :: _ =>
          let breach := Llm.Limits.LimitBreach.pendingEventBytes (limit + 1) limit
          expect ctx (label ++ ".record_provider")
            (record.observation.provider == Llm.Deployment.ProviderId.openAI)
          expect ctx (label ++ ".observation_limit_breach")
            (record.observation.outcome == .limitBreach breach)
          expect ctx (label ++ ".delivery_limit_breach")
            (record.delivery == Delivery.DeliveryOutcome.limitBreach breach)
          expect ctx (label ++ ".upstream_not_completed") (!record.upstreamCompleted)
          expectNat ctx (label ++ ".observation_response_bytes") validPrefix.size
            record.observation.responseBytes
          expectNat ctx (label ++ ".sse_events") 1 record.observation.sseEvents
          expect ctx (label ++ ".usage_partial")
            (record.observation.usage.availability == .partial)
          expect ctx (label ++ ".usage_input_known")
            (record.observation.usage.input == .known 14)
          expect ctx (label ++ ".usage_output_known")
            (record.observation.usage.output == .known 6)
          expect ctx (label ++ ".usage_total_missing")
            (record.observation.usage.totalReported == .missing)
          expect ctx (label ++ ".observation_not_truncated")
            (!record.observation.observationTruncated)
      | [] => recordFailure ctx (label ++ ".record_missing")

private def scenarioOpenAIStreamObservationTruncated (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let bound : Nat := 553
  let fixture ← bodyFixture ctx "responses/openai_stream_success.sse"
  let body ← bodyFixture ctx "openai_stream_chat.json"
  expect ctx "openai-stream-observation-truncated.done_marker_present"
    (containsSubstr ((String.fromUTF8? fixture).getD "") "data: [DONE]")
  expect ctx "openai-stream-observation-truncated.done_marker_after_bound"
    (!containsSubstr ((String.fromUTF8? (fixture.extract 0 bound)).getD "") "data: [DONE]")
  let controlSnap :=
    Llm.OpenAI.observeEnd
      (Llm.OpenAI.observeChunk
        { maxPendingEventBytes := 1048576, maxResponseBytes := some bound }
        Llm.OpenAI.observeStart fixture)
  expect ctx "openai-stream-observation-truncated.observation_truncated_control"
    controlSnap.observationTruncated
  expect ctx "openai-stream-observation-truncated.hard_breach_absent_control"
    (controlSnap.breach == none)
  expect ctx "openai-stream-observation-truncated.verified_done_control" controlSnap.done
  expect ctx "openai-stream-observation-truncated.classify_success_control"
    (Llm.OpenAI.classifyCleanEnd controlSnap == .success)
  expectNat ctx "openai-stream-observation-truncated.observed_bytes_control" bound
    controlSnap.observedBytes
  expectNat ctx "openai-stream-observation-truncated.event_count_control" 2
    controlSnap.eventCount
  expect ctx "openai-stream-observation-truncated.usage_partial_control"
    (controlSnap.usage.availability == .partial &&
      controlSnap.usage.input == .known 13 &&
      controlSnap.usage.output == .known 5 &&
      controlSnap.usage.totalReported == .known 18)
  withRoute ctx {
      exchangeDeadlineMs := 5000
      maxInFlight := 1
      maxResponseBytes := 4096
      streamLimits := { maxPendingEventBytes := 1048576, maxResponseBytes := some bound } }
      fun port => do
    setScenario ctx "openai-stream-success"
    let before ← snapshotProviders ctx
    let beforeRecords ← ctx.records.get
    let response ← sendStreamRawAtPort ctx port (rawOpenAIRequestAtPort ctx port body)
    let label := "openai-stream-observation-truncated"
    assertOpenAIStreamSuccess ctx label response fixture
      (expectedRequestId? := some "synthetic-openai-request-id-stream")
    expect ctx (label ++ ".full_bytes_delivered") (response.decoded == fixture)
    expectDispatchedOpenAI ctx label before
    checkOpenAIStreamUpstreamRequest ctx label (before.upstreamRequests + 1) body
    let observed ← waitForCondition
      (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 1000
    expect ctx (label ++ ".record_observed") observed
    let afterRecords ← ctx.records.get
    expectNat ctx (label ++ ".record_count_delta") 1
      (afterRecords.size - beforeRecords.size)
    match afterRecords.toList.reverse with
    | record :: _ =>
        expect ctx (label ++ ".record_provider")
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx (label ++ ".observation_success")
          (record.observation.outcome == .success)
        expect ctx (label ++ ".observation_truncated")
          record.observation.observationTruncated
        expect ctx (label ++ ".delivery_delivered")
          (record.delivery == .delivered)
        expect ctx (label ++ ".upstream_completed") record.upstreamCompleted
        expectNat ctx (label ++ ".observation_response_bytes") bound
          record.observation.responseBytes
        expectNat ctx (label ++ ".sse_events") 2 record.observation.sseEvents
        expect ctx (label ++ ".usage_partial")
          (record.observation.usage.availability == .partial)
        expect ctx (label ++ ".usage_input_known")
          (record.observation.usage.input == .known 13)
        expect ctx (label ++ ".usage_output_known")
          (record.observation.usage.output == .known 5)
        expect ctx (label ++ ".usage_total_known")
          (record.observation.usage.totalReported == .known 18)
    | [] => recordFailure ctx (label ++ ".record_missing")

private def scenarioOpenAIStreamPrecommitErrors (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let streamBody ← bodyFixture ctx "openai_stream_chat.json"
  let streamRequestFor (body : ByteArray) : ByteArray :=
    buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
      (defaultHeaders ctx body) body
  let statusCases : List (String × String × Nat × String × String) := [
    ("openai-stream-precommit.status-400", "openai-status-400", 400,
      "synthetic_openai_code", "invalid_request_error"),
    ("openai-stream-precommit.status-422", "openai-status-422", 422,
      "synthetic_openai_code", "invalid_request_error"),
    ("openai-stream-precommit.status-422-type-only", "openai-status-422-type-only", 422,
      "synthetic_openai_type", "invalid_request_error"),
    ("openai-stream-precommit.status-400-unsafe-code",
      "openai-status-400-unsafe-code", 400, "upstream_error", "invalid_request_error"),
    ("openai-stream-precommit.status-429", "openai-status-429", 429,
      "synthetic_openai_code", "invalid_request_error"),
    ("openai-stream-precommit.status-500", "openai-status-500", 500,
      "synthetic_openai_code", "server_error"),
    ("openai-stream-precommit.status-500-long-code", "openai-status-500-long-code", 500,
      "upstream_error", "server_error"),
    ("openai-stream-precommit.status-503", "openai-status-503", 503,
      "synthetic_openai_code", "server_error"),
    ("openai-stream-precommit.status-401", "openai-status-401", 502,
      "upstream_credential_failed", "server_error"),
    ("openai-stream-precommit.status-403", "openai-status-403", 502,
      "upstream_credential_failed", "server_error")
  ]
  for (label, scenario, status, code, errorType) in statusCases do
    setScenario ctx scenario
    let before ← snapshotProviders ctx
    let response ← sendRaw ctx (streamRequestFor streamBody)
    assertOpenAIStreamError ctx label response status code errorType none
    expectDispatchedOpenAI ctx label before
    checkOpenAIStreamUpstreamRequest ctx label (before.upstreamRequests + 1) streamBody
  setScenario ctx "openai-status-429-retry"
  let retryBefore ← snapshotProviders ctx
  let retryResponse ← sendRaw ctx (streamRequestFor streamBody)
  let retryLabel := "openai-stream-precommit.status-429-retry"
  assertOpenAIStreamFiniteError ctx retryLabel retryResponse 429
    "synthetic_openai_code" "invalid_request_error"
  expectHeader ctx retryLabel retryResponse "X-Request-Id"
    "synthetic-openai-request-id-429"
  expectHeader ctx retryLabel retryResponse "Retry-After" "120"
  expectDispatchedOpenAI ctx retryLabel retryBefore
  checkOpenAIStreamUpstreamRequest ctx retryLabel (retryBefore.upstreamRequests + 1)
    streamBody
  setScenario ctx "openai-status-503-retry-date"
  let retry503Before ← snapshotProviders ctx
  let retry503Response ← sendRaw ctx (streamRequestFor streamBody)
  let retry503Label := "openai-stream-precommit.status-503-retry-date"
  assertOpenAIStreamFiniteError ctx retry503Label retry503Response 503
    "synthetic_openai_code" "server_error"
  expectHeader ctx retry503Label retry503Response "X-Request-Id"
    "synthetic-openai-request-id-503"
  expectHeader ctx retry503Label retry503Response "Retry-After"
    "Wed, 21 Oct 2026 07:28:00 GMT"
  expectDispatchedOpenAI ctx retry503Label retry503Before
  checkOpenAIStreamUpstreamRequest ctx retry503Label
    (retry503Before.upstreamRequests + 1) streamBody
  setScenario ctx "openai-status-500-retry"
  let retry500Before ← snapshotProviders ctx
  let retry500Response ← sendRaw ctx (streamRequestFor streamBody)
  let retry500Label := "openai-stream-precommit.status-500-retry"
  assertOpenAIStreamError ctx retry500Label retry500Response 500
    "synthetic_openai_code" "server_error" none
  expectDispatchedOpenAI ctx retry500Label retry500Before
  checkOpenAIStreamUpstreamRequest ctx retry500Label
    (retry500Before.upstreamRequests + 1) streamBody
  for (label, scenario) in [
      ("openai-stream-precommit.non-sse-200", "openai-stream-non-sse-error"),
      ("openai-stream-precommit.malformed-head", "openai-stream-malformed-head")] do
    setScenario ctx scenario
    let before ← snapshotProviders ctx
    let response ← sendRaw ctx (streamRequestFor streamBody)
    assertOpenAIStreamError ctx label response 502 "upstream_failed" "server_error" none
    expectDispatchedOpenAI ctx label before
    checkOpenAIStreamUpstreamRequest ctx label (before.upstreamRequests + 1) streamBody
  withRoute ctx { exchangeDeadlineMs := 250 } fun port => do
    setScenario ctx "openai-stream-slow-head"
    let before ← snapshotProviders ctx
    let request := rawOpenAIRequestAtPort ctx port streamBody
    let response ← match ← tcpExchangeRawBounded port request 3000 with
      | some (.ok bytes) => pure (parseResponse bytes)
      | some (.error detail) =>
          recordFailure ctx s!"openai-stream-precommit.slow-head.transport: {detail}"
          pure {}
      | none =>
          recordFailure ctx "openai-stream-precommit.slow-head.settle_timeout"
          pure {}
    let label := "openai-stream-precommit.slow-head"
    assertOpenAIStreamError ctx label response 504 "upstream_deadline_exceeded"
      "server_error" none
    expectDispatchedOpenAI ctx label before
    checkOpenAIStreamUpstreamRequest ctx label (before.upstreamRequests + 1) streamBody
  for mode in ["missing", "refused", "throw"] do
    ctx.openAIStoreMode.set mode
    setScenario ctx "openai-stream-success"
    let before ← snapshotProviders ctx
    let response ← sendRaw ctx (streamRequestFor streamBody)
    let label := "openai-stream-precommit.credential-" ++ mode
    assertOpenAIStreamError ctx label response 500 "provider_credential_failed" "server_error"
      none
    expectNat ctx (label ++ ".openai_credential_lookup_count")
      (before.openAILookups + 1) (← ctx.openAILookups.get)
    expectNat ctx (label ++ ".deepseek_credential_lookup_count")
      before.deepSeekLookups (← ctx.lookups.get)
    expectNat ctx (label ++ ".upstream_request_count")
      before.upstreamRequests (← stubRequestCount ctx)
  ctx.openAIStoreMode.set "ok"
  let unknownBody :=
    "{\"model\":\"gpt-synthetic-unknown\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"unknown openai stream\"}]}".toUTF8
  setScenario ctx "openai-success"
  let unknownBefore ← snapshotProviders ctx
  let unknownResponse ← sendRaw ctx (streamRequestFor unknownBody)
  let unknownLabel := "openai-stream-precommit.unknown-deployment"
  assertOpenAIStreamError ctx unknownLabel unknownResponse 404 "deployment_not_found"
    "invalid_request_error" none
  expectNoProviderProviders ctx unknownLabel unknownBefore

private def scenarioStreamEarlyClose (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let holdFixture ← bodyFixture ctx "responses/stream_hold.sse"
  let fixture ← bodyFixture ctx "responses/stream_success.sse"
  let body ← bodyFixture ctx "stream_true.json"
  withRoute ctx { exchangeDeadlineMs := 5000, maxInFlight := 1 } fun port => do
    setScenario ctx "stream-hold"
    let before ← snapshot ctx
    let beforeRecords ← ctx.records.get
    let request := rawRequestAtPort ctx port body
    match ← tcpIncrementalRawBounded port request
        (fun decoded => decoded == holdFixture) (pure ()) true 4000 with
    | some (.ok bytes) =>
        let response := parseStreamResponse bytes
        expect ctx "stream-early-close.head_present" response.headPresent
        expectNat ctx "stream-early-close.status" 200 response.status
        expect ctx "stream-early-close.chunked"
          (containsSubstr response.transferEncoding "chunked")
        expect ctx "stream-early-close.first_chunk_delivered"
          (response.decoded == holdFixture)
        expect ctx "stream-early-close.no_terminal_chunk" (!response.terminalChunk)
        expect ctx "stream-early-close.incomplete" (!response.complete)
    | some (.error detail) =>
        recordFailure ctx s!"stream-early-close.transport: {detail}"
    | none => recordFailure ctx "stream-early-close.settle_timeout"
    let observed ← waitForCondition
      (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 400
    expect ctx "stream-early-close.record_observed" observed
    let afterRecords ← ctx.records.get
    expectNat ctx "stream-early-close.record_count_delta" 1
      (afterRecords.size - beforeRecords.size)
    match afterRecords.toList.reverse with
    | record :: _ =>
        expect ctx "stream-early-close.observation_cancelled"
          (record.observation.outcome == .cancelled)
        expect ctx "stream-early-close.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "stream-early-close.delivery_closed_early"
          (record.delivery == .closedEarly)
        expect ctx "stream-early-close.usage_partial"
          (record.observation.usage.availability == .partial)
        expect ctx "stream-early-close.usage_input_known"
          (record.observation.usage.input == .known 5)
        expect ctx "stream-early-close.usage_output_known"
          (record.observation.usage.output == .known 4)
        expect ctx "stream-early-close.usage_total_known"
          (record.observation.usage.totalReported == .known 9)
        expectNat ctx "stream-early-close.sse_events" 1 record.observation.sseEvents
    | [] => recordFailure ctx "stream-early-close.record_missing"
    expectDispatched ctx "stream-early-close" before
    checkUpstreamRequest ctx "stream-early-close" (before.2 + 1) body
      "text/event-stream"
    setScenario ctx "stream-success"
    let controlBefore ← snapshot ctx
    let controlRecords ← ctx.records.get
    let controlResponse ← sendStreamRawAtPort ctx port (rawRequestAtPort ctx port body)
    assertStreamSuccess ctx "stream-early-close.control" controlResponse fixture
      (expectedRequestId? := some "synthetic-request-id-stream")
    expectDispatched ctx "stream-early-close.control" controlBefore
    checkUpstreamRequest ctx "stream-early-close.control" (controlBefore.2 + 1) body
      "text/event-stream"
    let controlRecorded ← waitForCondition
      (do pure ((← ctx.records.get).size >= controlRecords.size + 1)) 400
    expect ctx "stream-early-close.control_recorded" controlRecorded
    let finalRecords ← ctx.records.get
    expectNat ctx "stream-early-close.control_record_delta" 1
      (finalRecords.size - controlRecords.size)
    match finalRecords.toList.reverse with
    | record :: _ =>
        expect ctx "stream-early-close.control_observation_success"
          (record.observation.outcome == .success)
        expect ctx "stream-early-close.control_upstream_completed"
          record.upstreamCompleted
        expect ctx "stream-early-close.control_delivery_delivered"
          (record.delivery == .delivered)
        expect ctx "stream-early-close.control_usage_complete"
          (record.observation.usage.availability == .complete)
        expect ctx "stream-early-close.control_usage_input_known"
          (record.observation.usage.input == .known 11)
        expect ctx "stream-early-close.control_usage_output_known"
          (record.observation.usage.output == .known 7)
    | [] => recordFailure ctx "stream-early-close.control_record_missing"

private def scenarioStreamDeliveryDistinction (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let usageFixture ← bodyFixture ctx "responses/stream_usage.sse"
  let successFixture ← bodyFixture ctx "responses/stream_success.sse"
  let body ← bodyFixture ctx "stream_true.json"
  expect ctx "stream-delivery-distinction.done_detector_control"
    (decodedContainsAscii "[DONE]" usageFixture)
  withRoute ctx { exchangeDeadlineMs := 5000, maxInFlight := 1 } fun port => do
    removeIfExists (ctx.syncDir ++ "/delivery-upstream-end-release")
    removeIfExists (ctx.syncDir ++ "/delivery-chunks-sent")
    setScenario ctx "stream-delivery-distinction"
    let before ← snapshot ctx
    let beforeRecords ← ctx.records.get
    let request := rawRequestAtPort ctx port body
    match ← tcpIncrementalRawBounded port request
        (fun decoded => decodedContainsAscii "[DONE]" decoded)
        (IO.FS.writeFile (ctx.syncDir ++ "/delivery-upstream-end-release") "end\n")
        true 4000 with
    | some (.ok bytes) =>
        let response := parseStreamResponse bytes
        expect ctx "stream-delivery-distinction.head_present" response.headPresent
        expectNat ctx "stream-delivery-distinction.status" 200 response.status
        expect ctx "stream-delivery-distinction.chunked"
          (containsSubstr response.transferEncoding "chunked")
        expect ctx "stream-delivery-distinction.decoded_usage_fixture"
          (response.decoded == usageFixture)
        expect ctx "stream-delivery-distinction.no_terminal_chunk"
          (!response.terminalChunk)
    | some (.error detail) =>
        recordFailure ctx s!"stream-delivery-distinction.transport: {detail}"
    | none => recordFailure ctx "stream-delivery-distinction.settle_timeout"
    let observed ← waitForCondition
      (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 400
    expect ctx "stream-delivery-distinction.record_observed" observed
    let afterRecords ← ctx.records.get
    expectNat ctx "stream-delivery-distinction.record_count_delta" 1
      (afterRecords.size - beforeRecords.size)
    match afterRecords.toList.reverse with
    | record :: _ =>
        expect ctx "stream-delivery-distinction.observation_success"
          (record.observation.outcome == .success)
        expect ctx "stream-delivery-distinction.upstream_completed"
          record.upstreamCompleted
        expect ctx "stream-delivery-distinction.delivery_closed_early"
          (record.delivery == .closedEarly)
        expect ctx "stream-delivery-distinction.usage_complete"
          (record.observation.usage.availability == .complete)
        expect ctx "stream-delivery-distinction.usage_input_known"
          (record.observation.usage.input == .known 11)
        expect ctx "stream-delivery-distinction.usage_output_known"
          (record.observation.usage.output == .known 7)
        expect ctx "stream-delivery-distinction.usage_total_known"
          (record.observation.usage.totalReported == .known 18)
        expectNat ctx "stream-delivery-distinction.sse_events" 3
          record.observation.sseEvents
    | [] => recordFailure ctx "stream-delivery-distinction.record_missing"
    expectDispatched ctx "stream-delivery-distinction" before
    checkUpstreamRequest ctx "stream-delivery-distinction" (before.2 + 1) body
      "text/event-stream"
    setScenario ctx "stream-success"
    let controlBefore ← snapshot ctx
    let controlRecords ← ctx.records.get
    let controlResponse ← sendStreamRawAtPort ctx port (rawRequestAtPort ctx port body)
    assertStreamSuccess ctx "stream-delivery-distinction.control" controlResponse
      successFixture (expectedRequestId? := some "synthetic-request-id-stream")
    expectDispatched ctx "stream-delivery-distinction.control" controlBefore
    checkUpstreamRequest ctx "stream-delivery-distinction.control"
      (controlBefore.2 + 1) body "text/event-stream"
    let controlRecorded ← waitForCondition
      (do pure ((← ctx.records.get).size >= controlRecords.size + 1)) 400
    expect ctx "stream-delivery-distinction.control_recorded" controlRecorded
    let finalRecords ← ctx.records.get
    expectNat ctx "stream-delivery-distinction.control_record_delta" 1
      (finalRecords.size - controlRecords.size)
    match finalRecords.toList.reverse with
    | record :: _ =>
        expect ctx "stream-delivery-distinction.control_observation_success"
          (record.observation.outcome == .success)
        expect ctx "stream-delivery-distinction.control_upstream_completed"
          record.upstreamCompleted
        expect ctx "stream-delivery-distinction.control_delivery_delivered"
          (record.delivery == .delivered)
        expect ctx "stream-delivery-distinction.control_usage_complete"
          (record.observation.usage.availability == .complete)
        expect ctx "stream-delivery-distinction.control_usage_input_known"
          (record.observation.usage.input == .known 11)
        expect ctx "stream-delivery-distinction.control_usage_output_known"
          (record.observation.usage.output == .known 7)
        expect ctx "stream-delivery-distinction.control_usage_total_known"
          (record.observation.usage.totalReported == .known 18)
    | [] => recordFailure ctx "stream-delivery-distinction.control_record_missing"

private def scenarioStreamDeadlineRaces (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let holdFixture ← bodyFixture ctx "responses/stream_hold.sse"
  let successFixture ← bodyFixture ctx "responses/stream_success.sse"
  let body ← bodyFixture ctx "stream_true.json"
  withRoute ctx { exchangeDeadlineMs := 150, maxInFlight := 1 } fun port => do
    let followSuccess (label : String) : IO Unit := do
      setScenario ctx "stream-success"
      let before ← snapshot ctx
      let beforeRecords ← ctx.records.get
      let response ← sendStreamRawAtPort ctx port (rawRequestAtPort ctx port body)
      assertStreamSuccess ctx label response successFixture
        (expectedRequestId? := some "synthetic-request-id-stream")
      expectDispatched ctx label before
      checkUpstreamRequest ctx label (before.2 + 1) body "text/event-stream"
      let recorded ← waitForCondition
        (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 400
      expect ctx (label ++ ".recorded") recorded
      let records ← ctx.records.get
      expectNat ctx (label ++ ".record_delta") 1 (records.size - beforeRecords.size)
      match records.toList.reverse with
      | record :: _ =>
          expect ctx (label ++ ".delivered")
            (record.observation.outcome == .success && record.upstreamCompleted &&
              record.delivery == .delivered)
      | [] => recordFailure ctx (label ++ ".record_missing")
    -- (a) upstream head stalls beyond the deadline: sanitised 504 pre-commit error.
    setScenario ctx "stream-slow-head"
    let aBefore ← snapshot ctx
    let aRecords ← ctx.records.get
    let aResponse ← match ← tcpExchangeRawBounded port (rawRequestAtPort ctx port body) 3000 with
      | some (.ok bytes) => pure (parseResponse bytes)
      | some (.error detail) =>
          recordFailure ctx s!"stream-deadline-races.slow-head.transport: {detail}"
          pure {}
      | none =>
          recordFailure ctx "stream-deadline-races.slow-head.settle_timeout"
          pure {}
    assertStreamError ctx "stream-deadline-races.slow-head" aResponse 504
      "upstream_deadline_exceeded" "server_error" none
    expectDispatched ctx "stream-deadline-races.slow-head" aBefore
    checkUpstreamRequest ctx "stream-deadline-races.slow-head" (aBefore.2 + 1) body
      "text/event-stream"
    let aObserved ← waitForCondition
      (do pure ((← ctx.records.get).size >= aRecords.size + 1)) 400
    expect ctx "stream-deadline-races.slow-head.record_observed" aObserved
    let aAfter ← ctx.records.get
    expectNat ctx "stream-deadline-races.slow-head.record_delta" 1
      (aAfter.size - aRecords.size)
    match aAfter.toList.reverse with
    | record :: _ =>
        expect ctx "stream-deadline-races.slow-head.observation_deadline"
          (record.observation.outcome == .deadline)
        expect ctx "stream-deadline-races.slow-head.delivery_deadline"
          (record.delivery == .deadline)
        expect ctx "stream-deadline-races.slow-head.upstream_not_completed"
          (!record.upstreamCompleted)
    | [] => recordFailure ctx "stream-deadline-races.slow-head.record_missing"
    followSuccess "stream-deadline-races.slow-head.sibling"
    -- (b) upstream head succeeds then the body stalls past the deadline.
    setScenario ctx "stream-stall-body"
    let bBefore ← snapshot ctx
    let bRecords ← ctx.records.get
    let bResponse ← match ← tcpExchangeRawBounded port (rawRequestAtPort ctx port body) 3000 with
      | some (.ok bytes) => pure (parseStreamResponse bytes)
      | some (.error detail) =>
          recordFailure ctx s!"stream-deadline-races.stall-body.transport: {detail}"
          pure {}
      | none =>
          recordFailure ctx "stream-deadline-races.stall-body.settle_timeout"
          pure {}
    expect ctx "stream-deadline-races.stall-body.head_present" bResponse.headPresent
    expectNat ctx "stream-deadline-races.stall-body.status" 200 bResponse.status
    expect ctx "stream-deadline-races.stall-body.chunked"
      (containsSubstr bResponse.transferEncoding "chunked")
    expect ctx "stream-deadline-races.stall-body.first_chunk_delivered"
      (bResponse.decoded == holdFixture)
    expect ctx "stream-deadline-races.stall-body.no_terminal_chunk"
      (!bResponse.terminalChunk)
    expect ctx "stream-deadline-races.stall-body.incomplete" (!bResponse.complete)
    expectDispatched ctx "stream-deadline-races.stall-body" bBefore
    checkUpstreamRequest ctx "stream-deadline-races.stall-body" (bBefore.2 + 1) body
      "text/event-stream"
    let bObserved ← waitForCondition
      (do pure ((← ctx.records.get).size >= bRecords.size + 1)) 400
    expect ctx "stream-deadline-races.stall-body.record_observed" bObserved
    let bAfter ← ctx.records.get
    expectNat ctx "stream-deadline-races.stall-body.record_delta" 1
      (bAfter.size - bRecords.size)
    match bAfter.toList.reverse with
    | record :: _ =>
        expect ctx "stream-deadline-races.stall-body.observation_deadline"
          (record.observation.outcome == .deadline)
        expect ctx "stream-deadline-races.stall-body.delivery_deadline"
          (record.delivery == .deadline)
        expect ctx "stream-deadline-races.stall-body.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "stream-deadline-races.stall-body.usage_partial"
          (record.observation.usage.availability == .partial)
        expect ctx "stream-deadline-races.stall-body.usage_input_known"
          (record.observation.usage.input == .known 5)
        expect ctx "stream-deadline-races.stall-body.usage_output_known"
          (record.observation.usage.output == .known 4)
    | [] => recordFailure ctx "stream-deadline-races.stall-body.record_missing"
    IO.sleep 60
    expectNat ctx "stream-deadline-races.stall-body.record_not_overwritten" (bRecords.size + 1)
      (← ctx.records.get).size
    followSuccess "stream-deadline-races.stall-body.sibling"
    -- (c) clean upstream end near the deadline settles exactly one first-wins outcome.
    setScenario ctx "stream-delayed-complete"
    let cBefore ← snapshot ctx
    let cRecords ← ctx.records.get
    let cResponse ← match ← tcpExchangeRawBounded port (rawRequestAtPort ctx port body) 4000 with
      | some (.ok bytes) => pure (parseStreamResponse bytes)
      | some (.error detail) =>
          recordFailure ctx s!"stream-deadline-races.race.transport: {detail}"
          pure {}
      | none =>
          recordFailure ctx "stream-deadline-races.race.settle_timeout"
          pure {}
    expect ctx "stream-deadline-races.race.head_present" cResponse.headPresent
    expectNat ctx "stream-deadline-races.race.status" 200 cResponse.status
    expect ctx "stream-deadline-races.race.chunked"
      (containsSubstr cResponse.transferEncoding "chunked")
    expectDispatched ctx "stream-deadline-races.race" cBefore
    checkUpstreamRequest ctx "stream-deadline-races.race" (cBefore.2 + 1) body
      "text/event-stream"
    let cObserved ← waitForCondition
      (do pure ((← ctx.records.get).size >= cRecords.size + 1)) 400
    expect ctx "stream-deadline-races.race.record_observed" cObserved
    let cAfter ← ctx.records.get
    expectNat ctx "stream-deadline-races.race.record_delta" 1
      (cAfter.size - cRecords.size)
    match cAfter.toList.reverse with
    | record :: _ =>
        if record.observation.outcome == .success then
          expect ctx "stream-deadline-races.race.success_completed"
            record.upstreamCompleted
          expect ctx "stream-deadline-races.race.success_delivery"
            (record.delivery == .delivered)
          expect ctx "stream-deadline-races.race.success_bytes"
            (cResponse.complete && cResponse.terminalChunk &&
              cResponse.decoded == successFixture)
          expect ctx "stream-deadline-races.race.success_usage_complete"
            (record.observation.usage.availability == .complete)
        else
          expect ctx "stream-deadline-races.race.deadline_outcome"
            (record.observation.outcome == .deadline)
          expect ctx "stream-deadline-races.race.deadline_delivery"
            (record.delivery == .deadline)
          expect ctx "stream-deadline-races.race.deadline_not_completed"
            (!record.upstreamCompleted)
          expect ctx "stream-deadline-races.race.deadline_no_fabricated_data"
            (!cResponse.terminalChunk &&
              isBytePrefix cResponse.decoded successFixture)
    | [] => recordFailure ctx "stream-deadline-races.race.record_missing"
    IO.sleep 60
    expectNat ctx "stream-deadline-races.race.single_record" (cRecords.size + 1)
      (← ctx.records.get).size
    expectNat ctx "stream-deadline-races.race.single_upstream_request" (cBefore.2 + 1)
      (← stubRequestCount ctx)
    expectNat ctx "stream-deadline-races.race.single_credential_lookup" (cBefore.1 + 1)
      (← ctx.lookups.get)
    followSuccess "stream-deadline-races.race.sibling"
    -- (d) early client close on a held stream settles cancelled/closedEarly first-wins.
    setScenario ctx "stream-stall-body"
    let dBefore ← snapshot ctx
    let dRecords ← ctx.records.get
    let dRequest := rawRequestAtPort ctx port body
    let dResponse ←
      match ← tcpIncrementalRawBounded port dRequest
          (fun decoded => decoded == holdFixture) (pure ()) true 4000 with
      | some (.ok bytes) => pure (parseStreamResponse bytes)
      | some (.error detail) =>
          recordFailure ctx s!"stream-deadline-races.early-close.transport: {detail}"
          pure {}
      | none =>
          recordFailure ctx "stream-deadline-races.early-close.settle_timeout"
          pure {}
    expect ctx "stream-deadline-races.early-close.head_present" dResponse.headPresent
    expectNat ctx "stream-deadline-races.early-close.status" 200 dResponse.status
    expect ctx "stream-deadline-races.early-close.chunked"
      (containsSubstr dResponse.transferEncoding "chunked")
    expect ctx "stream-deadline-races.early-close.decoded_hold_fixture"
      (dResponse.decoded == holdFixture)
    expect ctx "stream-deadline-races.early-close.no_terminal_chunk"
      (!dResponse.terminalChunk)
    expect ctx "stream-deadline-races.early-close.incomplete" (!dResponse.complete)
    expectDispatched ctx "stream-deadline-races.early-close" dBefore
    checkUpstreamRequest ctx "stream-deadline-races.early-close" (dBefore.2 + 1) body
      "text/event-stream"
    let dObserved ← waitForCondition
      (do pure ((← ctx.records.get).size >= dRecords.size + 1)) 400
    expect ctx "stream-deadline-races.early-close.record_observed" dObserved
    let dAfter ← ctx.records.get
    expectNat ctx "stream-deadline-races.early-close.record_delta" 1
      (dAfter.size - dRecords.size)
    match dAfter.toList.reverse with
    | record :: _ =>
        expect ctx "stream-deadline-races.early-close.observation_cancelled"
          (record.observation.outcome == .cancelled)
        expect ctx "stream-deadline-races.early-close.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "stream-deadline-races.early-close.delivery_closed_early"
          (record.delivery == .closedEarly)
        expect ctx "stream-deadline-races.early-close.usage_partial"
          (record.observation.usage.availability == .partial)
        expect ctx "stream-deadline-races.early-close.usage_input_known"
          (record.observation.usage.input == .known 5)
        expect ctx "stream-deadline-races.early-close.usage_output_known"
          (record.observation.usage.output == .known 4)
        expect ctx "stream-deadline-races.early-close.usage_total_known"
          (record.observation.usage.totalReported == .known 9)
    | [] => recordFailure ctx "stream-deadline-races.early-close.record_missing"
    IO.sleep 120
    expectNat ctx "stream-deadline-races.early-close.record_not_overwritten"
      (dRecords.size + 1) (← ctx.records.get).size
    followSuccess "stream-deadline-races.early-close.sibling"

private def taskIO {α : Type} (action : IO α) : LeanIn.Task.Async α :=
  LeanIn.Task.Async.ofIO action

private def scenarioOwnerExpiry (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let t0 : Nat := 1000000000
  let t50 := t0 + 50 * 1000000
  let t100 := t0 + 100 * 1000000
  let t150 := t0 + 150 * 1000000
  let nowRef ← IO.mkRef t0
  let detClock : LeanIn.Runtime.Clock := { ctx.clock with now := nowRef.get }
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let config ← makeConfigWith ctx {
    exchangeDeadlineMs := 600000
    maxInFlight := 2
    maxPendingHandoffs := 2
    handoffDeadlineMs := 100
    clock := some detClock
    onExchange := some (fun record => records.modify fun current => current.push record) }
  let runner ← Exchange.Runner.new config
  let owner ← Handoff.new detClock 100 2
  let testRunner : Exchange.Runner := { runner with handoff := owner }
  let deployments ← match buildDeployments ctx.stubPort with
    | .error error =>
        throw (IO.userError s!"owner-expiry deployment build failed: {reprStr error}")
    | .ok deployments => pure deployments
  let registry ← match Llm.Deployment.DeploymentRegistry.ofList deployments with
    | .error error =>
        throw (IO.userError s!"owner-expiry registry refused: {reprStr error}")
    | .ok registry => pure registry
  let clientConfig : LlmClientLeanin.ClientConfig := {
    deployments := registry
    requestLimits := { maxBodyBytes := maxBodyBytes }
    streamLimits := {}
    finiteMaxResponseBytes := maxResponseBytes
    maxResponseBytes := maxResponseBytes
    credentialStore := makeCredentialStore ctx.lookups ctx.storeMode
    openAICredentialStore := makeOpenAICredentialStore ctx.openAILookups ctx.openAIStoreMode
    hooks := ctx.hooks
    clock := ctx.clock
    caFile := some ctx.caFile
    serverName := none
    connectTimeout := Std.Time.Millisecond.Offset.ofNat 10000
    drainDeadlineMs := 5000 }
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let client := LlmClientLeanin.Client.new executor clientConfig
  let body ← bodyFixture ctx "stream_true.json"
  let input : Llm.Request.RequestInput := {
    provider := Llm.Deployment.ProviderId.deepSeek
    operation := .chatCompletions
    body := body
    nativeHeaders := [] }
  setScenario ctx "stream-hold"
  let before ← snapshot ctx
  let driver : LeanIn.Task.Async Unit := do
    let openHandle (label : String) :
        LeanIn.Task.Async (Option LlmClientLeanin.ExchangeHandle) := do
      match ← LlmClientLeanin.Client.openExchange client input with
      | .error _ =>
          taskIO (recordFailure ctx (label ++ ".open_error"))
          pure none
      | .ok handle =>
          match ← LlmClientLeanin.ExchangeHandle.head handle with
          | .error _ =>
              taskIO (recordFailure ctx (label ++ ".head_error"))
              pure none
          | .ok head =>
              taskIO (expectNat ctx (label ++ ".head_status") 200 head.status)
              pure (some handle)
    let handleA? ← openHandle "owner-expiry.handle_a"
    let handleB? ← openHandle "owner-expiry.handle_b"
    match handleA?, handleB? with
    | some handleA, some handleB =>
        let exchangeIdA ← taskIO (Exchange.Runner.nextExchangeId runner)
        let exchangeIdB ← taskIO (Exchange.Runner.nextExchangeId runner)
        let ids? ← taskIO do
          let reservedA ← Exchange.Runner.tryReserve runner
          let reservedB ← Exchange.Runner.tryReserve runner
          let reservedThird ← Exchange.Runner.tryReserve runner
          expect ctx "owner-expiry.reserve_a" reservedA
          expect ctx "owner-expiry.reserve_b" reservedB
          expect ctx "owner-expiry.reserve_full" (!reservedThird)
          let clockReadingA ← detClock.now
          expectNat ctx "owner-expiry.clock_t0" t0 clockReadingA
          match ← Handoff.reserve owner with
          | none =>
              recordFailure ctx "owner-expiry.reserve_ticket_a"
              pure none
          | some idA =>
              let depositedA ← Handoff.deposit owner idA exchangeIdA handleA
              expect ctx "owner-expiry.deposit_a" depositedA
              nowRef.set t50
              let clockReadingB ← detClock.now
              expectNat ctx "owner-expiry.clock_t50" t50 clockReadingB
              match ← Handoff.reserve owner with
              | none =>
                  recordFailure ctx "owner-expiry.reserve_ticket_b"
                  pure none
              | some idB =>
                  let depositedB ← Handoff.deposit owner idB exchangeIdB handleB
                  expect ctx "owner-expiry.deposit_b" depositedB
                  expect ctx "owner-expiry.distinct_tickets" (idA != idB)
                  expect ctx "owner-expiry.distinct_exchange_ids"
                    (exchangeIdA != exchangeIdB)
                  pure (some (idA, idB))
        match ids? with
        | none => pure ()
        | some (idA, idB) =>
            let reaped ← taskIO do
              nowRef.set t100
              Handoff.reapExpired owner
            let _ ← taskIO do
              let clockReadingA ← detClock.now
              expectNat ctx "owner-expiry.clock_t100" t100 clockReadingA
              expectNat ctx "owner-expiry.reap_a_count" 1 reaped.length
              match reaped with
              | [entryA] =>
                  expectNat ctx "owner-expiry.reap_a_id" idA entryA.id
                  expectNat ctx "owner-expiry.reap_a_exchange_id" exchangeIdA
                    entryA.exchangeId
                  expect ctx "owner-expiry.reap_a_phase_pending"
                    (entryA.phase == .pending)
                  expectNat ctx "owner-expiry.reap_a_expiry" t100 entryA.expiryNs
              | _ => recordFailure ctx "owner-expiry.reap_a_shape"
              match ← Handoff.claim owner idA with
              | .refused => pure ()
              | _ => recordFailure ctx "owner-expiry.claim_a_refused"
              let reapedAgain ← Handoff.reapExpired owner
              expectNat ctx "owner-expiry.reap_b_live" 0 reapedAgain.length
              match ← Handoff.claim owner idB with
              | .claimed entryB =>
                  expectNat ctx "owner-expiry.claim_b_id" idB entryB.id
                  expectNat ctx "owner-expiry.claim_b_exchange_id" exchangeIdB
                    entryB.exchangeId
                  expect ctx "owner-expiry.claim_b_phase_claimed"
                    (entryB.phase == .claimed)
                  expectNat ctx "owner-expiry.claim_b_expiry" t150 entryB.expiryNs
              | _ => recordFailure ctx "owner-expiry.claim_b_claimed"
              nowRef.set t150
              let reapedAtB ← Handoff.reapExpired owner
              expectNat ctx "owner-expiry.claimed_b_not_reaped" 0 reapedAtB.length
              match ← Handoff.claim owner idB with
              | .refused => pure ()
              | _ => recordFailure ctx "owner-expiry.second_claim_b_refused"
            let _ ← LlmClientLeanin.ExchangeHandle.cancel handleA
            let observationA ← LlmClientLeanin.ExchangeHandle.result handleA
            let _ ← taskIO do
              expect ctx "owner-expiry.a_observation_cancelled"
                (observationA.outcome == .cancelled)
              Exchange.Runner.release testRunner
              Exchange.Runner.emitRecordOnly testRunner exchangeIdA observationA .notRun
              let afterA ← records.get
              expectNat ctx "owner-expiry.a_record_delta" 1 afterA.size
              let aRecords := afterA.filter fun record =>
                record.exchangeId == exchangeIdA
              expectNat ctx "owner-expiry.a_record_count" 1 aRecords.size
              match aRecords.toList with
              | [record] =>
                  expect ctx "owner-expiry.a_record_outcome_cancelled"
                    (record.observation.outcome == .cancelled)
                  expect ctx "owner-expiry.a_record_not_completed"
                    (!record.upstreamCompleted)
                  expect ctx "owner-expiry.a_record_delivery_notRun"
                    (record.delivery == .notRun)
              | _ => recordFailure ctx "owner-expiry.a_record_shape"
              let refillA1 ← Exchange.Runner.tryReserve runner
              let refillA2 ← Exchange.Runner.tryReserve runner
              expect ctx "owner-expiry.a_one_release" refillA1
              expect ctx "owner-expiry.a_refill_full" (!refillA2)
              Exchange.Runner.finalizeClaimed testRunner idA exchangeIdA observationA
                .notRun
              let afterFinalizeA ← records.get
              expectNat ctx "owner-expiry.a_finalize_noop_records" 1 afterFinalizeA.size
              let finalizeReserve ← Exchange.Runner.tryReserve runner
              expect ctx "owner-expiry.a_finalize_noop_release" (!finalizeReserve)
            let _ ← LlmClientLeanin.ExchangeHandle.cancel handleB
            let observationB ← LlmClientLeanin.ExchangeHandle.result handleB
            let _ ← taskIO do
              expect ctx "owner-expiry.b_observation_cancelled"
                (observationB.outcome == .cancelled)
              let beforeB ← records.get
              expectNat ctx "owner-expiry.b_records_before_finalize" 1 beforeB.size
              Exchange.Runner.finalizeClaimed testRunner idB exchangeIdB observationB
                .closedEarly
              let afterB ← records.get
              expectNat ctx "owner-expiry.b_record_delta" 1
                (afterB.size - beforeB.size)
              let bRecords := afterB.filter fun record =>
                record.exchangeId == exchangeIdB
              expectNat ctx "owner-expiry.b_record_count" 1 bRecords.size
              match bRecords.toList with
              | [record] =>
                  expect ctx "owner-expiry.b_record_outcome_cancelled"
                    (record.observation.outcome == .cancelled)
                  expect ctx "owner-expiry.b_record_not_completed"
                    (!record.upstreamCompleted)
                  expect ctx "owner-expiry.b_record_delivery_closedEarly"
                    (record.delivery == .closedEarly)
              | _ => recordFailure ctx "owner-expiry.b_record_shape"
              let ids := afterB.toList.map fun record => record.exchangeId
              expectNat ctx "owner-expiry.two_distinct_exchange_ids" 2
                ids.eraseDups.length
              let refillB1 ← Exchange.Runner.tryReserve runner
              let refillB2 ← Exchange.Runner.tryReserve runner
              expect ctx "owner-expiry.b_one_release" refillB1
              expect ctx "owner-expiry.b_refill_full" (!refillB2)
              Exchange.Runner.finalizeClaimed testRunner idA exchangeIdA observationA
                .notRun
              Exchange.Runner.finalizeClaimed testRunner idB exchangeIdB observationB
                .closedEarly
              let afterRepeat ← records.get
              expectNat ctx "owner-expiry.repeat_finalize_records" 2
                afterRepeat.size
              let repeatReserve ← Exchange.Runner.tryReserve runner
              expect ctx "owner-expiry.repeat_finalize_no_release" (!repeatReserve)
            let _ ← taskIO (Exchange.Runner.shutdown runner)
            let _ ← taskIO do
              let afterShutdown ← records.get
              expectNat ctx "owner-expiry.shutdown_records" 2 afterShutdown.size
    | _, _ => pure ()
  let _ ← LeanIn.Runtime.runCarriers executor 1 driver
  let finalRecords ← records.get
  expectNat ctx "owner-expiry.final_records" 2 finalRecords.size
  expectNat ctx "owner-expiry.credential_lookups" (before.1 + 2) (← ctx.lookups.get)
  expectNat ctx "owner-expiry.upstream_requests" (before.2 + 2)
    (← stubRequestCount ctx)

private def waitForRecordCount (ctx : CheckState)
    (beforeRecords : Array Delivery.GatewayExchangeRecord) (delta : Nat)
    (attempts : Nat := 400) : IO Bool :=
  waitForCondition
    (do pure ((← ctx.records.get).size >= beforeRecords.size + delta)) attempts

private def expectFiniteRecord (ctx : CheckState) (label : String)
    (beforeRecords : Array Delivery.GatewayExchangeRecord)
    (expectedOutcome : Llm.Lifecycle.AttemptOutcome) :
    IO (Option Delivery.GatewayExchangeRecord) := do
  let observed ← waitForRecordCount ctx beforeRecords 1
  expect ctx (label ++ ".record_observed") observed
  IO.sleep 120
  let after ← ctx.records.get
  expectNat ctx (label ++ ".record_count_delta") 1 (after.size - beforeRecords.size)
  match after.toList.reverse with
  | record :: _ =>
      expect ctx (label ++ ".observation_outcome")
        (record.observation.outcome == expectedOutcome)
      expect ctx (label ++ ".upstream_completed")
        (record.upstreamCompleted == (expectedOutcome == .success))
      expect ctx (label ++ ".delivery_response_unconfirmed")
        (record.delivery == .responseUnconfirmed)
      pure (some record)
  | [] =>
      recordFailure ctx (label ++ ".record_missing")
      pure none

private def scenarioFiniteRecordSuccess (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  setScenario ctx "success"
  let body ← bodyFixture ctx "success_chat.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  let before ← snapshot ctx
  let beforeRecords ← ctx.records.get
  let response ← sendValid ctx body
  assertSuccess ctx "finite-record-success" response successBody
  expectDispatched ctx "finite-record-success" before
  checkUpstreamRequest ctx "finite-record-success" (before.2 + 1) body
  let firstRecord ← expectFiniteRecord ctx "finite-record-success" beforeRecords .success
  let beforeSecond ← snapshot ctx
  let beforeRecordsSecond ← ctx.records.get
  let secondResponse ← sendValid ctx body
  assertSuccess ctx "finite-record-success.second" secondResponse successBody
  expectDispatched ctx "finite-record-success.second" beforeSecond
  checkUpstreamRequest ctx "finite-record-success.second" (beforeSecond.2 + 1) body
  let secondRecord ← expectFiniteRecord ctx "finite-record-success.second"
    beforeRecordsSecond .success
  match firstRecord, secondRecord with
  | some first, some second =>
      expect ctx "finite-record-success.distinct_exchange_ids"
        (first.exchangeId != second.exchangeId)
  | _, _ => pure ()

private def scenarioFiniteRecordProviderError (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let body ← bodyFixture ctx "success_chat.json"
  setScenario ctx "status-400"
  let beforeStatus ← snapshot ctx
  let recordsBeforeStatus ← ctx.records.get
  let statusResponse ← sendValid ctx body
  assertError ctx "finite-record-provider-error.status-400" statusResponse 400
    "synthetic_provider_code" "invalid_request_error" none
  expectDispatched ctx "finite-record-provider-error.status-400" beforeStatus
  checkUpstreamRequest ctx "finite-record-provider-error.status-400"
    (beforeStatus.2 + 1) body
  let _ ← expectFiniteRecord ctx "finite-record-provider-error.status-400"
    recordsBeforeStatus (.providerError (some 400) none)
  setScenario ctx "provider-error"
  let beforeProvider ← snapshot ctx
  let recordsBeforeProvider ← ctx.records.get
  let providerResponse ← sendValid ctx body
  assertError ctx "finite-record-provider-error.provider-object" providerResponse 502
    "upstream_failed" "server_error" none
  expectDispatched ctx "finite-record-provider-error.provider-object" beforeProvider
  checkUpstreamRequest ctx "finite-record-provider-error.provider-object"
    (beforeProvider.2 + 1) body
  let _ ← expectFiniteRecord ctx "finite-record-provider-error.provider-object"
    recordsBeforeProvider (.providerError none (some "synthetic_provider_code"))
  setScenario ctx "success"
  let closedBody :=
    "{\"model\":\"deepseek-closed\",\"messages\":[{\"role\":\"user\",\"content\":\"closed\"}]}".toUTF8
  let beforeClosed ← snapshot ctx
  let recordsBeforeClosed ← ctx.records.get
  let closedResponse ← sendValid ctx closedBody
  assertError ctx "finite-record-provider-error.transport" closedResponse 502
    "upstream_failed" "server_error" none
  expectNat ctx "finite-record-provider-error.transport.credential_lookup_count"
    (beforeClosed.1 + 1) (← ctx.lookups.get)
  expectNat ctx "finite-record-provider-error.transport.upstream_request_count"
    beforeClosed.2 (← stubRequestCount ctx)
  let _ ← expectFiniteRecord ctx "finite-record-provider-error.transport"
    recordsBeforeClosed .transportFailure

private def scenarioFiniteRecordTimeout (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  setScenario ctx "deadline"
  let body ← bodyFixture ctx "success_chat.json"
  let before ← snapshot ctx
  let beforeRecords ← ctx.records.get
  let response ← sendValid ctx body
  assertError ctx "finite-record-timeout" response 504 "upstream_deadline_exceeded"
    "server_error" none
  expectDispatched ctx "finite-record-timeout" before
  checkUpstreamRequest ctx "finite-record-timeout" (before.2 + 1) body
  let _ ← expectFiniteRecord ctx "finite-record-timeout" beforeRecords .deadline

private def scenarioFiniteRecordNoDispatch (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  setScenario ctx "slow-success"
  removeIfExists (ctx.syncDir ++ "/capacity-release")
  let body ← bodyFixture ctx "success_chat.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  let before ← snapshot ctx
  let beforeRecords ← ctx.records.get
  let request := rawRequest ctx body (defaultHeaders ctx body)
  let task ← IO.asTask (tcpExchangeRaw ctx.port request) _root_.Task.Priority.dedicated
  let arrived ← waitForRequestCount ctx (before.2 + 1) 2000
  expect ctx "finite-record-no-dispatch.capacity.in_flight_dispatched" arrived
  let refusalResponse ← sendValid ctx body
  assertError ctx "finite-record-no-dispatch.capacity" refusalResponse 502
    "upstream_failed" "server_error" none
  expectNat ctx "finite-record-no-dispatch.capacity.refusal_record_count" 0
    ((← ctx.records.get).size - beforeRecords.size)
  expectNat ctx "finite-record-no-dispatch.capacity.refusal_lookup_count" (before.1 + 1)
    (← ctx.lookups.get)
  expectNat ctx "finite-record-no-dispatch.capacity.single_upstream_request" (before.2 + 1)
    (← stubRequestCount ctx)
  IO.FS.writeFile (ctx.syncDir ++ "/capacity-release") "go\n"
  let firstOutcome ← IO.wait task
  match firstOutcome with
  | .ok (.ok bytes) =>
      assertSuccess ctx "finite-record-no-dispatch.capacity.first_request"
        (parseResponse bytes) successBody
  | .ok (.error detail) =>
      recordFailure ctx s!"finite-record-no-dispatch.capacity.first.transport: {detail}"
  | .error error =>
      recordFailure ctx s!"finite-record-no-dispatch.capacity.first.task: {error}"
  expectNat ctx "finite-record-no-dispatch.capacity.final_lookup_count" (before.1 + 1)
    (← ctx.lookups.get)
  expectNat ctx "finite-record-no-dispatch.capacity.final_upstream_request_count"
    (before.2 + 1) (← stubRequestCount ctx)
  checkUpstreamRequest ctx "finite-record-no-dispatch.capacity.first_request"
    (before.2 + 1) body
  let firstRecord ← expectFiniteRecord ctx "finite-record-no-dispatch.capacity.first_request"
    beforeRecords .success
  let expectNoRecordAfter := fun (label : String)
      (beforeRecords : Array Delivery.GatewayExchangeRecord) => do
    expectNat ctx (label ++ ".record_count_delta") 0
      ((← ctx.records.get).size - beforeRecords.size)
  setScenario ctx "success"
  let recordsBeforeAuth ← ctx.records.get
  let beforeAuth ← snapshot ctx
  let responseAuth ← sendRaw ctx (rawRequest ctx body
    (removeHeader (defaultHeaders ctx body) "Authorization"))
  assertError ctx "finite-record-no-dispatch.missing-auth" responseAuth 401 "unauthorized"
    "authentication_error" none
  expectNoProvider ctx "finite-record-no-dispatch.missing-auth" beforeAuth
  expectNoRecordAfter "finite-record-no-dispatch.missing-auth" recordsBeforeAuth
  let recordsBeforeJson ← ctx.records.get
  let beforeJson ← snapshot ctx
  let malformedBody ← bodyFixture ctx "invalid_json.json"
  let responseJson ← sendRaw ctx (rawRequest ctx malformedBody
    (defaultHeaders ctx malformedBody))
  assertError ctx "finite-record-no-dispatch.invalid-json" responseJson 400 "invalid_json"
    "invalid_request_error" none
  expectNoProvider ctx "finite-record-no-dispatch.invalid-json" beforeJson
  expectNoRecordAfter "finite-record-no-dispatch.invalid-json" recordsBeforeJson
  let recordsBeforeUnknown ← ctx.records.get
  let beforeUnknown ← snapshot ctx
  let unknownBody :=
    "{\"model\":\"deepseek-unknown\",\"messages\":[{\"role\":\"user\",\"content\":\"unknown\"}]}".toUTF8
  let responseUnknown ← sendRaw ctx (rawRequest ctx unknownBody
    (defaultHeaders ctx unknownBody))
  assertError ctx "finite-record-no-dispatch.unknown-deployment" responseUnknown 404
    "deployment_not_found" "invalid_request_error" none
  expectNoProvider ctx "finite-record-no-dispatch.unknown-deployment" beforeUnknown
  expectNoRecordAfter "finite-record-no-dispatch.unknown-deployment" recordsBeforeUnknown
  for mode in ["missing", "refused", "throw"] do
    ctx.storeMode.set mode
    let label := "finite-record-no-dispatch.credential-" ++ mode
    setScenario ctx "success"
    let recordsBeforeCred ← ctx.records.get
    let beforeCred ← snapshot ctx
    let responseCred ← sendValid ctx body
    assertError ctx label responseCred 500 "provider_credential_failed" "server_error" none
    expectNat ctx (label ++ ".credential_lookup_count") (beforeCred.1 + 1)
      (← ctx.lookups.get)
    expectNat ctx (label ++ ".upstream_request_count") beforeCred.2
      (← stubRequestCount ctx)
    expectNoRecordAfter label recordsBeforeCred
  ctx.storeMode.set "ok"
  setScenario ctx "success"
  let beforeLater ← snapshot ctx
  let recordsBeforeLater ← ctx.records.get
  let laterResponse ← sendValid ctx body
  assertSuccess ctx "finite-record-no-dispatch.later" laterResponse successBody
  expectDispatched ctx "finite-record-no-dispatch.later" beforeLater
  checkUpstreamRequest ctx "finite-record-no-dispatch.later" (beforeLater.2 + 1) body
  let laterRecord ← expectFiniteRecord ctx "finite-record-no-dispatch.later"
    recordsBeforeLater .success
  match firstRecord, laterRecord with
  | some first, some later =>
      expect ctx "finite-record-no-dispatch.distinct_exchange_ids"
        (first.exchangeId != later.exchangeId)
  | _, _ => pure ()

private def scenarioFiniteRecordMixed (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let finiteBody ← bodyFixture ctx "success_chat.json"
  let finiteSuccess ← bodyFixture ctx "responses/success.json"
  let streamBody ← bodyFixture ctx "stream_true.json"
  let streamFixture ← bodyFixture ctx "responses/stream_success.sse"
  let beforeRecords ← ctx.records.get
  setScenario ctx "success"
  let beforeFinite ← snapshot ctx
  let finiteResponse ← sendValid ctx finiteBody
  assertSuccess ctx "finite-record-mixed.finite-success" finiteResponse finiteSuccess
  expectDispatched ctx "finite-record-mixed.finite-success" beforeFinite
  checkUpstreamRequest ctx "finite-record-mixed.finite-success"
    (beforeFinite.2 + 1) finiteBody
  setScenario ctx "stream-success"
  let beforeStream ← snapshot ctx
  let streamResponse ← sendStreamRaw ctx
    (rawRequest ctx streamBody (defaultHeaders ctx streamBody))
  assertStreamSuccess ctx "finite-record-mixed.stream-success" streamResponse streamFixture
    (expectedRequestId? := some "synthetic-request-id-stream")
  expectDispatched ctx "finite-record-mixed.stream-success" beforeStream
  checkUpstreamRequest ctx "finite-record-mixed.stream-success"
    (beforeStream.2 + 1) streamBody "text/event-stream"
  setScenario ctx "status-400"
  let beforeError ← snapshot ctx
  let errorResponse ← sendValid ctx finiteBody
  assertError ctx "finite-record-mixed.finite-error" errorResponse 400
    "synthetic_provider_code" "invalid_request_error" none
  expectDispatched ctx "finite-record-mixed.finite-error" beforeError
  checkUpstreamRequest ctx "finite-record-mixed.finite-error"
    (beforeError.2 + 1) finiteBody
  let observed ← waitForRecordCount ctx beforeRecords 3
  expect ctx "finite-record-mixed.records_observed" observed
  IO.sleep 120
  let afterRecords ← ctx.records.get
  expectNat ctx "finite-record-mixed.record_count_delta" 3
    (afterRecords.size - beforeRecords.size)
  match afterRecords.toList.drop beforeRecords.size with
  | [first, second, third] =>
      expect ctx "finite-record-mixed.finite_success_outcome"
        (first.observation.outcome == .success && first.upstreamCompleted &&
          first.delivery == .responseUnconfirmed)
      expect ctx "finite-record-mixed.stream_success_outcome"
        (second.observation.outcome == .success && second.upstreamCompleted &&
          second.delivery == .delivered)
      expect ctx "finite-record-mixed.finite_error_outcome"
        (third.observation.outcome == .providerError (some 400) none &&
          !third.upstreamCompleted && third.delivery == .responseUnconfirmed)
      let ids := [first.exchangeId, second.exchangeId, third.exchangeId]
      expect ctx "finite-record-mixed.distinct_exchange_ids"
        (ids.all fun id => (ids.filter (fun other => other == id)).length == 1)
  | _ => recordFailure ctx "finite-record-mixed.record_shape"

private def scenarioBoundedShutdown (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  for name in [
      "shutdown-role", "shutdown-finite-request", "shutdown-await-request",
      "shutdown-pending-request", "shutdown-pending-sent", "shutdown-pending-reset",
      "shutdown-pending-reset-done", "shutdown-pending-head-release",
      "shutdown-pending-head-sent", "shutdown-claimed-request",
      "shutdown-claimed-first-chunk-sent", "shutdown-phase4-first-chunk",
      "shutdown-release-finite", "shutdown-release-await"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  let config ← makeConfigWith ctx {
    maxInFlight := 4
    exchangeDeadlineMs := 30000
    handoffDeadlineMs := 5000
    maxPendingHandoffs := 4
    onExchange := some (fun record => records.modify fun current => current.push record) }
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  let chatBody ← bodyFixture ctx "stream_true.json"
  let reasonerBody ← bodyFixture ctx "stream_true_reasoner.json"
  let finiteBody ← bodyFixture ctx "success_chat.json"
  let peerPath := ctx.fixturesDir ++ "/../stream-peer.bun.js"
  let before ← snapshot ctx
  setScenario ctx "stream-shutdown-phases"
  IO.FS.writeFile (ctx.syncDir ++ "/shutdown-role") "finite\n"
  let finiteTask ← IO.asTask
    (tcpExchangeRaw port (rawRequestAtPort ctx port finiteBody))
    _root_.Task.Priority.dedicated
  let finiteArrived ← waitForRequestCount ctx (before.2 + 1) 2000
  expect ctx "bounded-shutdown.finite_dispatched" finiteArrived
  let finiteReady ← waitForPath (ctx.syncDir ++ "/shutdown-finite-request") 600
  expect ctx "bounded-shutdown.finite_ready" finiteReady
  IO.FS.writeFile (ctx.syncDir ++ "/shutdown-role") "await-head\n"
  let awaitTask ← IO.asTask
    (tcpExchangeRaw port (rawRequestAtPort ctx port reasonerBody))
    _root_.Task.Priority.dedicated
  let awaitArrived ← waitForRequestCount ctx (before.2 + 2) 2000
  expect ctx "bounded-shutdown.await_head_dispatched" awaitArrived
  let awaitReady ← waitForPath (ctx.syncDir ++ "/shutdown-await-request") 600
  expect ctx "bounded-shutdown.await_head_ready" awaitReady
  IO.FS.writeFile (ctx.syncDir ++ "/shutdown-role") "pending\n"
  let pendingChild ← IO.Process.spawn
    { cmd := "bun"
      args := #[peerPath, "shutdown-pending", toString port, ctx.fixturesDir, ctx.syncDir]
      stdout := .inherit
      stderr := .inherit }
  let pendingSent ← waitForPath (ctx.syncDir ++ "/shutdown-pending-sent") 600
  expect ctx "bounded-shutdown.pending_sent" pendingSent
  let pendingArrived ← waitForRequestCount ctx (before.2 + 3) 2000
  expect ctx "bounded-shutdown.pending_dispatched" pendingArrived
  let pendingReady ← waitForPath (ctx.syncDir ++ "/shutdown-pending-request") 600
  expect ctx "bounded-shutdown.pending_ready" pendingReady
  IO.FS.writeFile (ctx.syncDir ++ "/shutdown-pending-reset") "reset\n"
  let pendingReset ← waitForPath (ctx.syncDir ++ "/shutdown-pending-reset-done") 600
  expect ctx "bounded-shutdown.pending_reset_done" pendingReset
  let pendingExit ← pendingChild.wait
  expect ctx "bounded-shutdown.pending_peer_exit" (pendingExit == 0)
  IO.FS.writeFile (ctx.syncDir ++ "/shutdown-pending-head-release") "release\n"
  let pendingHeadSent ← waitForPath (ctx.syncDir ++ "/shutdown-pending-head-sent") 600
  expect ctx "bounded-shutdown.pending_head_sent" pendingHeadSent
  IO.sleep 150
  IO.FS.writeFile (ctx.syncDir ++ "/shutdown-role") "claimed\n"
  let claimedTask ← IO.asTask
    (tcpIncrementalRaw port (rawRequestAtPort ctx port chatBody)
      (fun decoded => decodedContainsAscii "Synthetic " decoded)
      (IO.FS.writeFile (ctx.syncDir ++ "/shutdown-phase4-first-chunk") "observed\n")
      false)
    _root_.Task.Priority.dedicated
  let claimedArrived ← waitForRequestCount ctx (before.2 + 4) 2000
  expect ctx "bounded-shutdown.claimed_dispatched" claimedArrived
  let claimedReady ← waitForPath (ctx.syncDir ++ "/shutdown-claimed-first-chunk-sent") 600
  expect ctx "bounded-shutdown.claimed_ready" claimedReady
  let claimedChunk ← waitForPath (ctx.syncDir ++ "/shutdown-phase4-first-chunk") 600
  expect ctx "bounded-shutdown.claimed_first_chunk_observed" claimedChunk
  expectNat ctx "bounded-shutdown.admitted_before_stop" 4
    (← Exchange.Runner.inFlightCount server.runner)
  let stopTask ← IO.asTask (server.stop) _root_.Task.Priority.dedicated
  let stopOutcome ← waitTaskBounded stopTask 8000
  match stopOutcome with
  | none => recordFailure ctx "bounded-shutdown.stop_watchdog_expired"
  | some (.error taskError) =>
      recordFailure ctx s!"bounded-shutdown.stop_task_error: {taskError}"
  | some (.ok (.error stopError)) =>
      recordFailure ctx s!"bounded-shutdown.stop_error: {stopError}"
  | some (.ok (.ok ())) => pure ()
  expect ctx "bounded-shutdown.stop_returned"
    (match stopOutcome with
     | some (.ok (.ok ())) => true
     | _ => false)
  expectNat ctx "bounded-shutdown.in_flight_after_stop" 0
    (← Exchange.Runner.inFlightCount server.runner)
  let recordsSettled ← waitForCondition (do pure ((← records.get).size >= 4)) 400
  expect ctx "bounded-shutdown.records_settled" recordsSettled
  IO.sleep 150
  let finalRecords ← records.get
  expectNat ctx "bounded-shutdown.record_count" 4 finalRecords.size
  let finiteRecords := finalRecords.filter fun record =>
    record.delivery == .responseUnconfirmed
  let preCommitRecords := finalRecords.filter fun record =>
    record.delivery == .preCommitError
  let pendingRecords := finalRecords.filter fun record =>
    record.delivery == .notRun
  let claimedRecords := finalRecords.filter fun record =>
    record.delivery == .closedEarly
  match finiteRecords.toList, preCommitRecords.toList,
      pendingRecords.toList, claimedRecords.toList with
  | [finiteRec], [preCommitRec], [pendingRec], [claimedRec] =>
      expect ctx "bounded-shutdown.finite_record_cancelled"
        (finiteRec.observation.outcome == .cancelled && !finiteRec.upstreamCompleted &&
          finiteRec.observation.requestedModel == "deepseek-chat")
      expect ctx "bounded-shutdown.pre_deposit_record_cancelled"
        (preCommitRec.observation.outcome == .cancelled &&
          !preCommitRec.upstreamCompleted &&
          preCommitRec.observation.requestedModel == "deepseek-reasoner")
      expect ctx "bounded-shutdown.pending_record_cancelled"
        (pendingRec.observation.outcome == .cancelled && !pendingRec.upstreamCompleted &&
          pendingRec.observation.requestedModel == "deepseek-chat")
      expect ctx "bounded-shutdown.claimed_record_cancelled"
        (claimedRec.observation.outcome == .cancelled && !claimedRec.upstreamCompleted &&
          claimedRec.observation.requestedModel == "deepseek-chat")
      let ids := [finiteRec.exchangeId, preCommitRec.exchangeId,
        pendingRec.exchangeId, claimedRec.exchangeId]
      expect ctx "bounded-shutdown.distinct_exchange_ids"
        (ids.eraseDups.length == ids.length)
  | _, _, _, _ => recordFailure ctx "bounded-shutdown.record_shape"
  let anyUpstreamClosed (number : Nat) : IO Bool := do
    let peerClosed ← stubField ctx number "peer_closed"
    let stubEnded ← stubField ctx number "stub_ended"
    pure (peerClosed == "true" || stubEnded == "true")
  let allUpstreamClosed ← waitForCondition (do
    let first ← anyUpstreamClosed (before.2 + 1)
    let second ← anyUpstreamClosed (before.2 + 2)
    let third ← anyUpstreamClosed (before.2 + 3)
    let fourth ← anyUpstreamClosed (before.2 + 4)
    pure (first && second && third && fourth)) 400
  expect ctx "bounded-shutdown.upstream_all_closed" allUpstreamClosed
  for offset in [1, 2, 3, 4] do
    expect ctx ("bounded-shutdown.upstream_closed_" ++ toString offset)
      (← anyUpstreamClosed (before.2 + offset))
  expectNat ctx "bounded-shutdown.upstream_request_count" (before.2 + 4)
    (← stubRequestCount ctx)
  checkUpstreamRequest ctx "bounded-shutdown.finite_request" (before.2 + 1) finiteBody
  checkUpstreamRequest ctx "bounded-shutdown.await_head_request" (before.2 + 2)
    reasonerBody "text/event-stream"
  checkUpstreamRequest ctx "bounded-shutdown.pending_request" (before.2 + 3)
    chatBody "text/event-stream"
  checkUpstreamRequest ctx "bounded-shutdown.claimed_request" (before.2 + 4)
    chatBody "text/event-stream"
  let secondShutdownOk ← try
      let _ ← Exchange.Runner.shutdown server.runner
      pure true
    catch error =>
      recordFailure ctx s!"bounded-shutdown.second_shutdown_error: {error}"
      pure false
  expect ctx "bounded-shutdown.second_shutdown_ok" secondShutdownOk
  IO.sleep 150
  expectNat ctx "bounded-shutdown.records_after_second_shutdown" 4
    (← records.get).size
  expectNat ctx "bounded-shutdown.in_flight_after_second_shutdown" 0
    (← Exchange.Runner.inFlightCount server.runner)
  expectNat ctx "bounded-shutdown.upstream_requests_after_second_shutdown"
    (before.2 + 4) (← stubRequestCount ctx)
  IO.FS.writeFile (ctx.syncDir ++ "/shutdown-release-finite") "release\n"
  IO.FS.writeFile (ctx.syncDir ++ "/shutdown-release-await") "release\n"
  let _ ← waitTaskBounded finiteTask 2000
  let _ ← waitTaskBounded awaitTask 2000
  let _ ← waitTaskBounded claimedTask 2000

private def makeShutdownConfigWith (ctx : CheckState) (args : ConfigArgs)
    (shutdownDeadlineMs : Nat) : IO GatewayConfig := do
  let clock := args.clock.getD ctx.clock
  let onExchange :=
    args.onExchange.getD (fun record => ctx.records.modify fun records => records.push record)
  match StaticBearer.ofString bearerSecret with
  | .error error => throw (IO.userError s!"static bearer refused: {reprStr error}")
  | .ok bearer =>
      match buildDeployments ctx.stubPort with
      | .error error => throw (IO.userError s!"deployment build failed: {reprStr error}")
      | .ok deployments =>
          match GatewayConfig.create deployments bearer
              (makeCredentialStore ctx.lookups ctx.storeMode) ctx.hooks clock
              (requestLimits := { maxBodyBytes := maxBodyBytes })
              (maxResponseBytes := args.maxResponseBytes)
              (maxInFlight := args.maxInFlight)
              (exchangeDeadlineMs := args.exchangeDeadlineMs)
              (readDeadlineMs := args.readDeadlineMs)
              (caFile := some ctx.caFile)
              (handoffDeadlineMs := args.handoffDeadlineMs)
              (maxPendingHandoffs := args.maxPendingHandoffs)
              (streamLimits := args.streamLimits)
              (onExchange := onExchange)
              (shutdownDeadlineMs := shutdownDeadlineMs)
              (openAICredentialStore :=
                makeOpenAICredentialStore ctx.openAILookups ctx.openAIStoreMode) with
          | .ok config => pure config
          | .error error => throw (IO.userError s!"gateway config refused: {reprStr error}")

private def scenarioBoundedShutdownReport (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let beforeConfig ← snapshot ctx
  let defaultInputs ← match StaticBearer.ofString bearerSecret, buildDeployments ctx.stubPort with
    | .ok bearer, .ok deployments => pure (some (bearer, deployments))
    | _, _ => pure none
  match defaultInputs with
  | none => recordFailure ctx "bounded-shutdown-report.config_inputs"
  | some (bearer, deployments) =>
      let defaultResult := GatewayConfig.create deployments bearer
        (makeCredentialStore ctx.lookups ctx.storeMode) ctx.hooks ctx.clock
        (openAICredentialStore :=
          makeOpenAICredentialStore ctx.openAILookups ctx.openAIStoreMode)
      match defaultResult with
      | .ok config =>
          expectNat ctx "bounded-shutdown-report.config_default_shutdown_deadline" 5000
            config.shutdownDeadlineMs
          expectNat ctx "bounded-shutdown-report.config_default_max_in_flight" 4
            config.maxInFlight
          expectNat ctx "bounded-shutdown-report.config_default_exchange_deadline" 30000
            config.exchangeDeadlineMs
          expectNat ctx "bounded-shutdown-report.config_default_read_deadline" 30000
            config.readDeadlineMs
          expectNat ctx "bounded-shutdown-report.config_default_handoff_deadline" 5000
            config.handoffDeadlineMs
          expectNat ctx "bounded-shutdown-report.config_default_max_pending_handoffs" 4
            config.maxPendingHandoffs
          expectNat ctx "bounded-shutdown-report.config_default_max_response_bytes" 1048576
            config.maxResponseBytes
      | .error error =>
          recordFailure ctx s!"bounded-shutdown-report.config_default_refused: {reprStr error}"
      let zeroResult := GatewayConfig.create deployments bearer
        (makeCredentialStore ctx.lookups ctx.storeMode) ctx.hooks ctx.clock
        (openAICredentialStore :=
          makeOpenAICredentialStore ctx.openAILookups ctx.openAIStoreMode)
        (shutdownDeadlineMs := 0)
      match zeroResult with
      | .error (.invalidRequest (some "shutdownDeadlineMs")) => pure ()
      | .error other =>
          recordFailure ctx
            s!"bounded-shutdown-report.config_zero_refusal: unexpected {reprStr other}"
      | .ok _ => recordFailure ctx "bounded-shutdown-report.config_zero_accepted"
  expectNat ctx "bounded-shutdown-report.config_no_provider_work_lookups" beforeConfig.1
    (← ctx.lookups.get)
  expectNat ctx "bounded-shutdown-report.config_no_provider_work_upstream" beforeConfig.2
    (← stubRequestCount ctx)
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  for name in ["shutdown-role", "shutdown-claimed-request",
      "shutdown-claimed-first-chunk-sent", "shutdown-phase4-first-chunk"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  let config ← makeShutdownConfigWith ctx {
    maxInFlight := 2
    exchangeDeadlineMs := 30000
    handoffDeadlineMs := 5000
    maxPendingHandoffs := 4
    onExchange := some (fun record => records.modify fun current => current.push record) } 300
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  let chatBody ← bodyFixture ctx "stream_true.json"
  let before ← snapshot ctx
  setScenario ctx "stream-shutdown-phases"
  IO.FS.writeFile (ctx.syncDir ++ "/shutdown-role") "claimed\n"
  let claimedTask ← IO.asTask
    (tcpIncrementalRaw port (rawRequestAtPort ctx port chatBody)
      (fun decoded => decodedContainsAscii "Synthetic " decoded)
      (IO.FS.writeFile (ctx.syncDir ++ "/shutdown-phase4-first-chunk") "observed\n")
      false)
    _root_.Task.Priority.dedicated
  let claimedArrived ← waitForRequestCount ctx (before.2 + 1) 2000
  expect ctx "bounded-shutdown-report.claimed_dispatched" claimedArrived
  let claimedReady ← waitForPath (ctx.syncDir ++ "/shutdown-claimed-first-chunk-sent") 600
  expect ctx "bounded-shutdown-report.claimed_ready" claimedReady
  let claimedChunk ← waitForPath (ctx.syncDir ++ "/shutdown-phase4-first-chunk") 600
  expect ctx "bounded-shutdown-report.claimed_first_chunk_observed" claimedChunk
  expectNat ctx "bounded-shutdown-report.admitted_before_stop" 1
    (← Exchange.Runner.inFlightCount server.runner)
  let stopTask ← IO.asTask (server.stop) _root_.Task.Priority.dedicated
  let stopOutcome ← waitTaskBounded stopTask 3000
  match stopOutcome with
  | none => recordFailure ctx "bounded-shutdown-report.stop_watchdog_expired"
  | some (.error taskError) =>
      recordFailure ctx s!"bounded-shutdown-report.stop_task_error: {taskError}"
  | some (.ok (.error stopError)) =>
      recordFailure ctx s!"bounded-shutdown-report.stop_error: {stopError}"
  | some (.ok (.ok ())) => pure ()
  expect ctx "bounded-shutdown-report.stop_ok"
    (match stopOutcome with
     | some (.ok (.ok ())) => true
     | _ => false)
  match ← Route.GatewayServer.lastShutdownReport server with
  | none => recordFailure ctx "bounded-shutdown-report.last_report_missing"
  | some report =>
      expect ctx "bounded-shutdown-report.last_report_complete" report.complete
      expect ctx "bounded-shutdown-report.last_report_remaining_empty"
        (report.remaining == [])
      expectNat ctx "bounded-shutdown-report.last_report_remaining_count" 0
        report.remainingCount
      expectEq ctx "bounded-shutdown-report.last_report_diagnostic"
        "gateway shutdown complete" (Exchange.ShutdownReport.diagnostic report)
      let secondReport? ← try
          pure (some (← Exchange.Runner.shutdown server.runner))
        catch error =>
          recordFailure ctx s!"bounded-shutdown-report.second_shutdown_error: {error}"
          pure none
      match secondReport? with
      | some second =>
          expect ctx "bounded-shutdown-report.second_report_same"
            (second.complete == report.complete && second.remaining == report.remaining)
      | none => recordFailure ctx "bounded-shutdown-report.second_report_missing"
      match ← Route.GatewayServer.lastShutdownReport server with
      | some stored =>
          expect ctx "bounded-shutdown-report.second_last_report_same"
            (stored.complete == report.complete && stored.remaining == report.remaining)
      | none => recordFailure ctx "bounded-shutdown-report.second_last_report_missing"
  expect ctx "bounded-shutdown-report.shutdown_incomplete_false"
    (!(← Exchange.Runner.shutdownIncomplete server.runner))
  expectNat ctx "bounded-shutdown-report.shutdown_incomplete_count" 0
    (← Exchange.Runner.shutdownIncompleteCount server.runner)
  expect ctx "bounded-shutdown-report.runner_remaining_ids_empty"
    ((← Exchange.Runner.shutdownRemainingIds server.runner) == [])
  expect ctx "bounded-shutdown-report.server_shutdown_incomplete_false"
    (!(← Route.GatewayServer.shutdownIncomplete server))
  expectNat ctx "bounded-shutdown-report.server_shutdown_incomplete_count" 0
    (← Route.GatewayServer.shutdownIncompleteCount server)
  expect ctx "bounded-shutdown-report.server_remaining_ids_empty"
    ((← Route.GatewayServer.shutdownRemainingIds server) == [])
  let settled ← waitForCondition (do pure ((← records.get).size >= 1)) 400
  expect ctx "bounded-shutdown-report.records_settled" settled
  IO.sleep 120
  let finalRecords ← records.get
  expectNat ctx "bounded-shutdown-report.record_count" 1 finalRecords.size
  match finalRecords.toList with
  | [record] =>
      expect ctx "bounded-shutdown-report.record_cancelled_closed_early"
        (record.observation.outcome == .cancelled && !record.upstreamCompleted &&
          record.delivery == .closedEarly)
  | _ => recordFailure ctx "bounded-shutdown-report.record_shape"
  expectNat ctx "bounded-shutdown-report.in_flight_after_stop" 0
    (← Exchange.Runner.inFlightCount server.runner)
  expectNat ctx "bounded-shutdown-report.records_after_second_shutdown" 1
    (← records.get).size
  expectNat ctx "bounded-shutdown-report.in_flight_after_second_shutdown" 0
    (← Exchange.Runner.inFlightCount server.runner)
  let _ ← waitTaskBounded claimedTask 2000

private def scenarioBoundedShutdownIncomplete (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let runnerRecords ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let runnerConfig ← makeShutdownConfigWith ctx {
    maxInFlight := 2
    exchangeDeadlineMs := 30000
    onExchange := some (fun record =>
      runnerRecords.modify fun current => current.push record) } 50
  let runner ← Exchange.Runner.new runnerConfig
  match ← Exchange.Runner.admitFinite runner with
  | none => recordFailure ctx "bounded-shutdown-incomplete.runner.admit_failed"
  | some id =>
      expect ctx "bounded-shutdown-incomplete.runner.admission_active_before"
        (← Exchange.Runner.admissionActive runner id)
      let shutdownTask ← IO.asTask (Exchange.Runner.shutdown runner)
        _root_.Task.Priority.dedicated
      let report? ← waitTaskBounded shutdownTask 2000
      match report? with
      | none => recordFailure ctx "bounded-shutdown-incomplete.runner.shutdown_watchdog"
      | some (.error taskError) =>
          recordFailure ctx s!"bounded-shutdown-incomplete.runner.task_error: {taskError}"
      | some (.ok report) =>
          expect ctx "bounded-shutdown-incomplete.runner.report_incomplete"
            (!report.complete)
          expect ctx "bounded-shutdown-incomplete.runner.remaining_is_admitted"
            (report.remaining == [id])
          expectNat ctx "bounded-shutdown-incomplete.runner.remaining_count" 1
            report.remainingCount
          let diagnostic := Exchange.ShutdownReport.diagnostic report
          expect ctx "bounded-shutdown-incomplete.runner.diagnostic_names_incomplete"
            (containsSubstr diagnostic "incomplete gateway shutdown")
          expect ctx "bounded-shutdown-incomplete.runner.diagnostic_names_count"
            (containsSubstr diagnostic "1")
          expect ctx "bounded-shutdown-incomplete.runner.diagnostic_names_id"
            (containsSubstr diagnostic (toString id))
          expect ctx "bounded-shutdown-incomplete.runner.diagnostic_bounded"
            (!diagnostic.isEmpty && diagnostic.length < 512)
          expect ctx "bounded-shutdown-incomplete.runner.last_report_matches"
            (match ← Exchange.Runner.lastShutdownReport runner with
             | some stored =>
                 stored.complete == report.complete &&
                   stored.remaining == report.remaining
             | none => false)
          expect ctx "bounded-shutdown-incomplete.runner.shutdown_incomplete"
            (← Exchange.Runner.shutdownIncomplete runner)
          expectNat ctx "bounded-shutdown-incomplete.runner.incomplete_count" 1
            (← Exchange.Runner.shutdownIncompleteCount runner)
          expect ctx "bounded-shutdown-incomplete.runner.remaining_ids"
            ((← Exchange.Runner.shutdownRemainingIds runner) == [id])
          expect ctx "bounded-shutdown-incomplete.runner.admission_active"
            (← Exchange.Runner.admissionActive runner id)
          expectNat ctx "bounded-shutdown-incomplete.runner.in_flight" 1
            (← Exchange.Runner.inFlightCount runner)
          expectNat ctx "bounded-shutdown-incomplete.runner.record_count" 0
            (← runnerRecords.get).size
      try
        Exchange.Runner.settleAdmittedNoObservation runner id
        let _ ← Exchange.Runner.shutdown runner
        pure ()
      catch _ => pure ()
  let routeRecords ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let routeConfig ← makeShutdownConfigWith ctx {
    maxInFlight := 2
    exchangeDeadlineMs := 30000
    onExchange := some (fun record =>
      routeRecords.modify fun current => current.push record) } 50
  let server ← Route.start routeConfig 0 2
  match ← Exchange.Runner.admitStreaming server.runner with
  | none => recordFailure ctx "bounded-shutdown-incomplete.route.admit_failed"
  | some id =>
      expect ctx "bounded-shutdown-incomplete.route.admission_active_before"
        (← Exchange.Runner.admissionActive server.runner id)
      let stopTask ← IO.asTask (server.stop) _root_.Task.Priority.dedicated
      let stopOutcome ← waitTaskBounded stopTask 3000
      match stopOutcome with
      | none => recordFailure ctx "bounded-shutdown-incomplete.route.stop_watchdog"
      | some (.error taskError) =>
          recordFailure ctx s!"bounded-shutdown-incomplete.route.task_error: {taskError}"
      | some (.ok (.ok ())) =>
          recordFailure ctx "bounded-shutdown-incomplete.route.stop_returned_ok"
      | some (.ok (.error (.userError message))) =>
          expect ctx "bounded-shutdown-incomplete.route.message_names_incomplete"
            (containsSubstr message "incomplete gateway shutdown")
          expect ctx "bounded-shutdown-incomplete.route.message_names_count"
            (containsSubstr message "1")
          expect ctx "bounded-shutdown-incomplete.route.message_names_id"
            (containsSubstr message (toString id))
      | some (.ok (.error stopError)) =>
          recordFailure ctx
            s!"bounded-shutdown-incomplete.route.unexpected_error: {stopError}"
      match ← Route.GatewayServer.lastShutdownReport server with
      | some report =>
          expect ctx "bounded-shutdown-incomplete.route.report_incomplete"
            (!report.complete)
          expect ctx "bounded-shutdown-incomplete.route.remaining_is_admitted"
            (report.remaining == [id])
          expectNat ctx "bounded-shutdown-incomplete.route.remaining_count" 1
            report.remainingCount
      | none => recordFailure ctx "bounded-shutdown-incomplete.route.last_report_missing"
      expect ctx "bounded-shutdown-incomplete.route.shutdown_incomplete"
        (← Route.GatewayServer.shutdownIncomplete server)
      expectNat ctx "bounded-shutdown-incomplete.route.incomplete_count" 1
        (← Route.GatewayServer.shutdownIncompleteCount server)
      expect ctx "bounded-shutdown-incomplete.route.remaining_ids"
        ((← Route.GatewayServer.shutdownRemainingIds server) == [id])
      expect ctx "bounded-shutdown-incomplete.route.admission_active"
        (← Exchange.Runner.admissionActive server.runner id)
      expectNat ctx "bounded-shutdown-incomplete.route.in_flight" 1
        (← Exchange.Runner.inFlightCount server.runner)
      expectNat ctx "bounded-shutdown-incomplete.route.record_count" 0
        (← routeRecords.get).size
      try
        Exchange.Runner.settleAdmittedNoObservation server.runner id
        let _ ← Exchange.Runner.shutdown server.runner
        pure ()
      catch _ => pure ()

private def scenarioShutdownDataCapacity (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  for name in ["cl-peer-a-paused", "cl-peer-a-capture", "cl-peer-a-closed",
      "cl-b-start", "cl-peer-b-first-chunk", "cl-a-close", "cl-b-release",
      "cl-peer-b-capture", "cl-upstream-backpressured", "cl-a-request",
      "cl-b-request", "cl-a-first-chunk-sent", "cl-b-first-chunk-sent",
      "sd-peer-b-done", "sd-peer-release-a", "sd-peer-a-closed"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  let config ← makeShutdownConfigWith ctx {
    maxInFlight := 2
    exchangeDeadlineMs := 30000
    maxResponseBytes := 65536 * 1024
    handoffDeadlineMs := 5000
    maxPendingHandoffs := 4
    streamLimits := { maxPendingEventBytes := 1024 * 1024, maxResponseBytes := none }
    onExchange := some (fun record => records.modify fun current => current.push record) } 500
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  let chatBody ← bodyFixture ctx "stream_true.json"
  let reasonerBody ← bodyFixture ctx "stream_true_reasoner.json"
  let streamFixture ← bodyFixture ctx "responses/stream_success.sse"
  let peerPath := ctx.fixturesDir ++ "/../stream-peer.bun.js"
  let before ← snapshot ctx
  setScenario ctx "stream-cross-lane-capacity"
  let child ← IO.Process.spawn
    { cmd := "bun"
      args := #[peerPath, "shutdown-data-capacity", toString port, ctx.fixturesDir, ctx.syncDir]
      stdout := .inherit
      stderr := .inherit }
  let aPaused ← waitForPath (ctx.syncDir ++ "/cl-peer-a-paused") 1200
  expect ctx "shutdown-data-capacity.a_head_paused" aPaused
  let aChunkSent ← waitForPath (ctx.syncDir ++ "/cl-a-first-chunk-sent") 400
  expect ctx "shutdown-data-capacity.a_first_chunk_sent" aChunkSent
  let backpressureReady ← waitForPath (ctx.syncDir ++ "/cl-upstream-backpressured") 3200
  expect ctx "shutdown-data-capacity.upstream_backpressure_observed" backpressureReady
  let backpressureText ← readSyncText ctx "cl-upstream-backpressured"
  expect ctx "shutdown-data-capacity.upstream_backpressure_reached"
    (containsSubstr backpressureText "reached=true")
  emit "shutdown_data_capacity_backpressure_signal"
    (trimText (String.intercalate ";" (backpressureText.splitOn "\n")))
  IO.FS.writeFile (ctx.syncDir ++ "/cl-b-start") "start\n"
  let bFirstChunk ← waitForPath (ctx.syncDir ++ "/cl-peer-b-first-chunk") 1200
  expect ctx "shutdown-data-capacity.b_first_chunk_observed" bFirstChunk
  expectNat ctx "shutdown-data-capacity.active_count_with_b" 2
    (← Exchange.Runner.activeExchangeCount server.runner)
  IO.FS.writeFile (ctx.syncDir ++ "/cl-b-release") "release\n"
  let bDelivered ← waitForCondition (do
      let current ← records.get
      pure (current.any fun record =>
        record.observation.requestedModel == "deepseek-chat" &&
          record.delivery == .delivered)) 800
  expect ctx "shutdown-data-capacity.b_delivered_before_stop" bDelivered
  let bPeerDone ← waitForPath (ctx.syncDir ++ "/sd-peer-b-done") 600
  expect ctx "shutdown-data-capacity.b_peer_done" bPeerDone
  expectNat ctx "shutdown-data-capacity.in_flight_before_stop" 1
    (← Exchange.Runner.inFlightCount server.runner)
  let stopTask ← IO.asTask (server.stop) _root_.Task.Priority.dedicated
  let stopOutcome ← waitTaskBounded stopTask 3000
  match stopOutcome with
  | none => recordFailure ctx "shutdown-data-capacity.stop_watchdog_expired"
  | some (.error taskError) =>
      recordFailure ctx s!"shutdown-data-capacity.stop_task_error: {taskError}"
  | some (.ok (.error stopError)) =>
      recordFailure ctx s!"shutdown-data-capacity.stop_error: {stopError}"
  | some (.ok (.ok ())) => pure ()
  expect ctx "shutdown-data-capacity.stop_ok"
    (match stopOutcome with
     | some (.ok (.ok ())) => true
     | _ => false)
  match ← Route.GatewayServer.lastShutdownReport server with
  | none => recordFailure ctx "shutdown-data-capacity.last_report_missing"
  | some report =>
      expect ctx "shutdown-data-capacity.report_complete" report.complete
      expect ctx "shutdown-data-capacity.report_remaining_empty"
        (report.remaining == [])
      expectNat ctx "shutdown-data-capacity.report_remaining_count" 0
        report.remainingCount
      expectEq ctx "shutdown-data-capacity.report_diagnostic"
        "gateway shutdown complete" (Exchange.ShutdownReport.diagnostic report)
  expect ctx "shutdown-data-capacity.shutdown_incomplete_false"
    (!(← Route.GatewayServer.shutdownIncomplete server))
  expectNat ctx "shutdown-data-capacity.shutdown_incomplete_count" 0
    (← Route.GatewayServer.shutdownIncompleteCount server)
  expect ctx "shutdown-data-capacity.remaining_ids_empty"
    ((← Route.GatewayServer.shutdownRemainingIds server) == [])
  expectNat ctx "shutdown-data-capacity.in_flight_after_stop" 0
    (← Exchange.Runner.inFlightCount server.runner)
  let recordsSettled ← waitForCondition (do pure ((← records.get).size >= 2)) 400
  expect ctx "shutdown-data-capacity.records_settled" recordsSettled
  IO.sleep 150
  let finalRecords ← records.get
  expectNat ctx "shutdown-data-capacity.record_count" 2 finalRecords.size
  let aRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-reasoner"
  let bRecords := finalRecords.filter fun record =>
    record.observation.requestedModel == "deepseek-chat"
  expectNat ctx "shutdown-data-capacity.a_record_count" 1 aRecords.size
  expectNat ctx "shutdown-data-capacity.b_record_count" 1 bRecords.size
  match aRecords.toList, bRecords.toList with
  | [aRecord], [bRecord] =>
      expect ctx "shutdown-data-capacity.a_cancelled_closed_early"
        (aRecord.observation.outcome == .cancelled &&
          aRecord.delivery == .closedEarly && !aRecord.upstreamCompleted)
      expect ctx "shutdown-data-capacity.b_delivered_success"
        (bRecord.observation.outcome == .success && bRecord.upstreamCompleted &&
          bRecord.delivery == .delivered)
      expect ctx "shutdown-data-capacity.distinct_exchange_ids"
        (aRecord.exchangeId != bRecord.exchangeId)
  | _, _ => recordFailure ctx "shutdown-data-capacity.record_shape"
  IO.FS.writeFile (ctx.syncDir ++ "/sd-peer-release-a") "release\n"
  let aPeerClosed ← waitForPath (ctx.syncDir ++ "/sd-peer-a-closed") 800
  expect ctx "shutdown-data-capacity.a_peer_closed" aPeerClosed
  let peerExit ← child.wait
  expect ctx "shutdown-data-capacity.peer_exit_zero" (peerExit == 0)
  match ← readPeerCapture (ctx.syncDir ++ "/cl-peer-a-capture") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "shutdown_data_capacity_a_terminal_chunk" (toString parsed.terminalChunk)
      expect ctx "shutdown-data-capacity.a_wire_head_present" parsed.headPresent
      expectNat ctx "shutdown-data-capacity.a_wire_status" 200 parsed.status
      expect ctx "shutdown-data-capacity.a_wire_decoded_prefix_nonempty"
        (!parsed.decoded.isEmpty)
      expect ctx "shutdown-data-capacity.a_wire_no_terminal_chunk" (!parsed.terminalChunk)
      expect ctx "shutdown-data-capacity.a_wire_incomplete" (!parsed.complete)
  | none => recordFailure ctx "shutdown-data-capacity.a_capture_missing"
  match ← readPeerCapture (ctx.syncDir ++ "/cl-peer-b-capture") with
  | some bytes =>
      let parsed := parseStreamResponse bytes
      emit "shutdown_data_capacity_b_status" (toString parsed.status)
      emit "shutdown_data_capacity_b_terminal_chunk" (toString parsed.terminalChunk)
      assertStreamSuccess ctx "shutdown-data-capacity.b" parsed streamFixture
        (expectedRequestId? := some "synthetic-request-id-cl-b")
  | none => recordFailure ctx "shutdown-data-capacity.b_capture_missing"
  let aUpstreamClosed ← waitForStubField ctx (before.2 + 1) "peer_closed" "true" 800
  expect ctx "shutdown-data-capacity.a_upstream_peer_closed" aUpstreamClosed
  expectEq ctx "shutdown-data-capacity.a_upstream_stub_ended" "false"
    (← stubField ctx (before.2 + 1) "stub_ended")
  expectEq ctx "shutdown-data-capacity.b_upstream_peer_closed" "false"
    (← stubField ctx (before.2 + 2) "peer_closed")
  expectEq ctx "shutdown-data-capacity.b_upstream_stub_ended" "true"
    (← stubField ctx (before.2 + 2) "stub_ended")
  expectNat ctx "shutdown-data-capacity.upstream_request_count" (before.2 + 2)
    (← stubRequestCount ctx)
  expectNat ctx "shutdown-data-capacity.credential_lookups" (before.1 + 2)
    (← ctx.lookups.get)
  checkUpstreamRequest ctx "shutdown-data-capacity.a_request" (before.2 + 1)
    reasonerBody "text/event-stream"
  checkUpstreamRequest ctx "shutdown-data-capacity.b_request" (before.2 + 2)
    chatBody "text/event-stream"
  let secondReport? ← try
      pure (some (← Exchange.Runner.shutdown server.runner))
    catch error =>
      recordFailure ctx s!"shutdown-data-capacity.second_shutdown_error: {error}"
      pure none
  match secondReport? with
  | some second =>
      expect ctx "shutdown-data-capacity.second_report_complete"
        (second.complete && second.remaining == [])
  | none => recordFailure ctx "shutdown-data-capacity.second_report_missing"
  IO.sleep 150
  expectNat ctx "shutdown-data-capacity.records_after_second_shutdown" 2
    (← records.get).size
  expectNat ctx "shutdown-data-capacity.in_flight_after_second_shutdown" 0
    (← Exchange.Runner.inFlightCount server.runner)
private def withRouteServer (ctx : CheckState) (config : GatewayConfig)
    (action : Route.GatewayServer → Nat → IO Unit) : IO Unit := do
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  action server port
  let stopped ← try
      server.stop
    catch error =>
      recordFailure ctx s!"route_server_stop: {error}"
      pure (.ok ())
  match stopped with
  | .ok () => pure ()
  | .error error => recordFailure ctx s!"route_server_outcome: {error}"

private def exchangeParsedAtPort (ctx : CheckState) (label : String) (port : Nat)
    (request : ByteArray) (capMs : Nat := 4000) : IO ParsedResponse := do
  match ← tcpExchangeRawBounded port request capMs with
  | some (.ok bytes) => pure (parseResponse bytes)
  | some (.error detail) =>
      recordFailure ctx s!"{label}.transport: {detail}"
      pure {}
  | none =>
      recordFailure ctx s!"{label}.settle_timeout"
      pure {}

private def expectLocalRecordDelta (ctx : CheckState) (label : String)
    (records : IO.Ref (Array Delivery.GatewayExchangeRecord)) (beforeCount : Nat) :
    IO (Option Delivery.GatewayExchangeRecord) := do
  let observed ← waitForCondition
    (do pure ((← records.get).size >= beforeCount + 1)) 800
  expect ctx (label ++ ".record_observed") observed
  IO.sleep 80
  let after ← records.get
  expectNat ctx (label ++ ".record_count_delta") 1 (after.size - beforeCount)
  match after.toList.drop beforeCount with
  | [record] => pure (some record)
  | _ =>
      recordFailure ctx (label ++ ".record_shape")
      pure none

private def expectRecordPayloadFree (ctx : CheckState) (label : String)
    (record : Delivery.GatewayExchangeRecord) : IO Unit := do
  let text := reprStr record
  let requestText ← readFixtureText ctx "requests/openai_success_chat.json"
  let responseText ← readFixtureText ctx "responses/openai_success.json"
  let streamText ← readFixtureText ctx "responses/openai_stream_success.sse"
  expect ctx (label ++ ".payload_detector_control_request")
    (containsSubstr requestText "Synthetic OpenAI gateway request.")
  expect ctx (label ++ ".payload_detector_control_response")
    (containsSubstr responseText "Synthetic OpenAI gateway answer.")
  expect ctx (label ++ ".payload_detector_control_stream")
    (containsSubstr streamText "OpenAI stream answer.")
  expect ctx (label ++ ".provider_secret_detector_control")
    (containsSubstr ("x " ++ openAIProviderSecret ++ " y") openAIProviderSecret)
  expect ctx (label ++ ".caller_bearer_detector_control")
    (containsSubstr ("x " ++ bearerSecret ++ " y") bearerSecret)
  expect ctx (label ++ ".provider_secret_absent")
    (!containsSubstr text openAIProviderSecret)
  expect ctx (label ++ ".caller_bearer_absent") (!containsSubstr text bearerSecret)
  expect ctx (label ++ ".request_body_marker_absent")
    (!containsSubstr text "Synthetic OpenAI gateway request.")
  expect ctx (label ++ ".response_body_marker_absent")
    (!containsSubstr text "Synthetic OpenAI gateway answer.")
  expect ctx (label ++ ".stream_body_marker_absent")
    (!containsSubstr text "OpenAI stream answer.")
  expect ctx (label ++ ".model_fact_present")
    (containsSubstr text "gpt-synthetic-gateway")

private def openAIResponsesLimitBody (size : Nat) : ByteArray :=
  let base :=
    "{\"model\":\"gpt-synthetic-responses\",\"stream\":false,\"input\":\"limit-responses\"}".toUTF8
  if size <= base.size then
    base.extract 0 size
  else
    let padding := ByteArray.mk ((List.replicate (size - base.size) (32 : UInt8)).toArray)
    base ++ padding

private def sendOpenAIResponsesRequest (ctx : CheckState) (target : String)
    (body : ByteArray) (headers : List (String × String)) : IO ParsedResponse :=
  sendRaw ctx (buildRequest "POST" target "HTTP/1.1" headers body)

private def sendOpenAIResponsesValid (ctx : CheckState) (body : ByteArray) :
    IO ParsedResponse := do
  sendOpenAIResponsesRequest ctx openAIResponsesPath body (defaultHeaders ctx body)

private def expectOpenAIResponsesRefusal (ctx : CheckState) (label scenario : String)
    (request : ByteArray) (status : Nat) (code : String) (errorType : String)
    (param : Option String) : IO Unit := do
  setScenario ctx scenario
  let before ← snapshotProviders ctx
  let response ← sendRaw ctx request
  assertError ctx label response status code errorType param
  expectNoProviderProviders ctx label before

private def rawOpenAIResponsesRequestAtPort (_ctx : CheckState) (port : Nat)
    (body : ByteArray) : ByteArray :=
  buildRequest "POST" openAIResponsesPath "HTTP/1.1" (defaultHeadersAtPort port body) body

private def checkOpenAIResponsesStreamUpstreamRequest (ctx : CheckState) (label : String)
    (number : Nat) (fixtureBytes : ByteArray) : IO Unit :=
  checkUpstreamRequest ctx label number fixtureBytes "text/event-stream"
    "/v1/responses" ("Bearer " ++ openAIProviderSecret)

private def expectOpenAIResponsesProviderErrorSanitised (ctx : CheckState) (label : String)
    (response : ParsedResponse) : IO Unit := do
  let responseText := (String.fromUTF8? response.body).getD ""
  let providerErrorText ← readFixtureText ctx "responses/openai_responses_provider_error.json"
  expect ctx (label ++ ".openai_responses_provider_marker_detector_control")
    (containsSubstr providerErrorText "provider-secret-marker")
  expect ctx (label ++ ".openai_responses_provider_marker_absent")
    (!containsSubstr responseText "provider-secret-marker")
  expect ctx (label ++ ".openai_responses_provider_url_absent")
    (!containsSubstr responseText "provider.invalid")
  expect ctx (label ++ ".openai_responses_provider_account_absent")
    (!containsSubstr responseText "account-9876")
  expectOpenAIProviderSecretAbsent ctx label response.body

private def assertOpenAIResponsesStreamSuccess (ctx : CheckState) (label : String)
    (response : StreamParsedResponse) (expectedBody : ByteArray)
    (expectedRequestId? : Option String := none) : IO Unit := do
  assertStreamSuccess ctx label response expectedBody
    (expectedRequestId? := expectedRequestId?)
  expectOpenAIProviderSecretAbsent ctx label response.decoded

private def assertOpenAIResponsesStreamError (ctx : CheckState) (label : String)
    (response : ParsedResponse) (status : Nat) (code : String) (errorType : String)
    (param : Option String := none) : IO Unit := do
  assertStreamError ctx label response status code errorType param
  expectOpenAIResponsesProviderErrorSanitised ctx label response

private def assertOpenAIResponsesStreamFiniteError (ctx : CheckState) (label : String)
    (response : ParsedResponse) (status : Nat) (code : String) (errorType : String) :
    IO Unit := do
  assertError ctx label response status code errorType none
  expectNat ctx (label ++ ".transfer_encoding_absent_count") 0
    (headerValues response "Transfer-Encoding").length
  expectOpenAIResponsesProviderErrorSanitised ctx label response

private def expectRecordPayloadFreeResponses (ctx : CheckState) (label : String)
    (record : Delivery.GatewayExchangeRecord) : IO Unit := do
  let text := reprStr record
  let requestText ← readFixtureText ctx "requests/openai_responses_finite.json"
  let streamRequestText ← readFixtureText ctx "requests/openai_responses_stream.json"
  let responseText ← readFixtureText ctx "responses/openai_responses_finite.json"
  let streamText ← readFixtureText ctx "responses/openai_responses_stream_success.sse"
  expect ctx (label ++ ".payload_detector_control_request")
    (containsSubstr requestText "Synthetic OpenAI Responses gateway request.")
  expect ctx (label ++ ".payload_detector_control_stream_request")
    (containsSubstr streamRequestText "Synthetic OpenAI Responses gateway stream request.")
  expect ctx (label ++ ".payload_detector_control_response")
    (containsSubstr responseText "Synthetic OpenAI Responses gateway finite answer.")
  expect ctx (label ++ ".payload_detector_control_stream")
    (containsSubstr streamText "gateway stream answer.")
  expect ctx (label ++ ".provider_secret_detector_control")
    (containsSubstr ("x " ++ openAIProviderSecret ++ " y") openAIProviderSecret)
  expect ctx (label ++ ".caller_bearer_detector_control")
    (containsSubstr ("x " ++ bearerSecret ++ " y") bearerSecret)
  expect ctx (label ++ ".provider_secret_absent")
    (!containsSubstr text openAIProviderSecret)
  expect ctx (label ++ ".caller_bearer_absent") (!containsSubstr text bearerSecret)
  expect ctx (label ++ ".request_body_marker_absent")
    (!containsSubstr text "Synthetic OpenAI Responses gateway request.")
  expect ctx (label ++ ".stream_request_body_marker_absent")
    (!containsSubstr text "Synthetic OpenAI Responses gateway stream request.")
  expect ctx (label ++ ".response_body_marker_absent")
    (!containsSubstr text "Synthetic OpenAI Responses gateway finite answer.")
  expect ctx (label ++ ".stream_body_marker_absent")
    (!containsSubstr text "gateway stream answer.")
  expect ctx (label ++ ".model_fact_present")
    (containsSubstr text "gpt-synthetic-responses")

private def expectOpenAIResponsesProviderCredentialFailure (ctx : CheckState)
    (label mode : String) : IO Unit := do
  ctx.openAIStoreMode.set mode
  ctx.storeMode.set "ok"
  setScenario ctx "openai-responses-success"
  let body ← bodyFixture ctx "openai_responses_finite.json"
  let before ← snapshotProviders ctx
  let response ← sendOpenAIResponsesValid ctx body
  assertError ctx label response 500 "provider_credential_failed" "server_error" none
  expectOpenAIProviderSecretAbsent ctx label response.body
  expectNat ctx (label ++ ".deepseek_credential_lookup_count")
    before.deepSeekLookups (← ctx.lookups.get)
  expectNat ctx (label ++ ".openai_credential_lookup_count")
    (before.openAILookups + 1) (← ctx.openAILookups.get)
  expectNat ctx (label ++ ".upstream_request_count")
    before.upstreamRequests (← stubRequestCount ctx)

private def scenarioOpenAIUnimplementedTargets (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let body ← bodyFixture ctx "openai_success_chat.json"
  let headers := defaultHeaders ctx body
  let successBody ← bodyFixture ctx "responses/openai_success.json"
  setScenario ctx "openai-success"
  let supportedBefore ← snapshotProviders ctx
  let supportedResponse ← sendOpenAIValid ctx body
  assertSuccess ctx "openai-unimplemented-targets.supported_route" supportedResponse
    successBody
  expectOpenAIProviderSecretAbsent ctx "openai-unimplemented-targets.supported_route"
    supportedResponse.body
  expectDispatchedOpenAI ctx "openai-unimplemented-targets.supported_route"
    supportedBefore
  checkUpstreamRequest ctx "openai-unimplemented-targets.supported_route"
    (supportedBefore.upstreamRequests + 1) body
    (expectedPath := "/v1/chat/completions")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
  let responsesBody ← bodyFixture ctx "openai_responses_finite.json"
  let responsesSuccessBody ← bodyFixture ctx "responses/openai_responses_finite.json"
  setScenario ctx "openai-responses-success"
  let responsesBefore ← snapshotProviders ctx
  let responsesResponse ← sendOpenAIResponsesValid ctx responsesBody
  assertSuccess ctx "openai-unimplemented-targets.supported_responses_route"
    responsesResponse responsesSuccessBody
  expectOpenAIProviderSecretAbsent ctx
    "openai-unimplemented-targets.supported_responses_route" responsesResponse.body
  expectDispatchedOpenAI ctx "openai-unimplemented-targets.supported_responses_route"
    responsesBefore
  checkUpstreamRequest ctx "openai-unimplemented-targets.supported_responses_route"
    (responsesBefore.upstreamRequests + 1) responsesBody
    (expectedPath := "/v1/responses")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
  let beforeRecords ← ctx.records.get
  let targets := [
    "/anthropic/v1/messages",
    "/azure/openai/deployments/synthetic/chat/completions",
    "/v1/responses",
    "/openai/v1/completions",
    "/openai/v1/embeddings",
    "/openai/v1/audio/speech"
  ]
  for target in targets do
    let request := buildRequest "POST" target "HTTP/1.1" headers responsesBody
    expectOpenAIRefusal ctx ("openai-unimplemented-targets." ++ target)
      "openai-responses-success" request 404 "route_not_found" "invalid_request_error" none
  expectNat ctx "openai-unimplemented-targets.record_count_delta" 0
    ((← ctx.records.get).size - beforeRecords.size)

private def scenarioOpenAIDeadline (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let scenarioBefore ← snapshotProviders ctx
  let finiteBody ← bodyFixture ctx "openai_success_chat.json"
  let streamBody ← bodyFixture ctx "openai_stream_chat.json"
  let holdFixture ← bodyFixture ctx "responses/openai_stream_hold.sse"
  let successBody ← bodyFixture ctx "responses/openai_success.json"
  let streamSuccess ← bodyFixture ctx "responses/openai_stream_success.sse"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let observer : Delivery.ExchangeObserver :=
    fun record => records.modify fun current => current.push record
  let deadlineConfig ← makeConfigWith ctx {
    exchangeDeadlineMs := 150
    maxInFlight := 1
    onExchange := some observer }
  withRouteServer ctx deadlineConfig fun server port => do
    setScenario ctx "openai-deadline"
    let finiteBefore ← snapshotProviders ctx
    let finiteRecords ← records.get
    let finiteResponse ← exchangeParsedAtPort ctx "openai-deadline.finite" port
      (rawOpenAIRequestAtPort ctx port finiteBody) 3000
    assertError ctx "openai-deadline.finite" finiteResponse 504
      "upstream_deadline_exceeded" "server_error" none
    expectOpenAIProviderSecretAbsent ctx "openai-deadline.finite" finiteResponse.body
    expectDispatchedOpenAI ctx "openai-deadline.finite" finiteBefore
    checkUpstreamRequest ctx "openai-deadline.finite" (finiteBefore.upstreamRequests + 1)
      finiteBody (expectedPath := "/v1/chat/completions")
      (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
    match ← expectLocalRecordDelta ctx "openai-deadline.finite" records finiteRecords.size with
    | some record =>
        expect ctx "openai-deadline.finite.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-deadline.finite.record_model"
          (record.observation.observedModel == none)
        expect ctx "openai-deadline.finite.record_outcome_deadline"
          (record.observation.outcome == .deadline)
        expect ctx "openai-deadline.finite.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-deadline.finite.record_delivery_response_unconfirmed"
          (record.delivery == .responseUnconfirmed)
    | none => pure ()
    expect ctx "openai-deadline.finite.permit_released"
      ((← Exchange.Runner.inFlightCount server.runner) == 0)
    setScenario ctx "openai-stream-slow-head"
    let headBefore ← snapshotProviders ctx
    let headRecords ← records.get
    let headResponse ← exchangeParsedAtPort ctx "openai-deadline.stream-head" port
      (rawOpenAIRequestAtPort ctx port streamBody) 3000
    assertOpenAIStreamFiniteError ctx "openai-deadline.stream-head" headResponse 504
      "upstream_deadline_exceeded" "server_error"
    expectDispatchedOpenAI ctx "openai-deadline.stream-head" headBefore
    checkOpenAIStreamUpstreamRequest ctx "openai-deadline.stream-head"
      (headBefore.upstreamRequests + 1) streamBody
    match ← expectLocalRecordDelta ctx "openai-deadline.stream-head" records headRecords.size with
    | some record =>
        expect ctx "openai-deadline.stream-head.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-deadline.stream-head.record_model"
          (record.observation.observedModel == none)
        expect ctx "openai-deadline.stream-head.record_outcome_deadline"
          (record.observation.outcome == .deadline)
        expect ctx "openai-deadline.stream-head.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-deadline.stream-head.record_delivery_deadline"
          (record.delivery == .deadline)
    | none => pure ()
    expect ctx "openai-deadline.stream-head.permit_released"
      ((← Exchange.Runner.inFlightCount server.runner) == 0)
    setScenario ctx "openai-stream-hold"
    let bodyBefore ← snapshotProviders ctx
    let bodyRecords ← records.get
    let bodyResponse ←
      match ← tcpExchangeRawBounded port
          (rawOpenAIRequestAtPort ctx port streamBody) 3000 with
      | some (.ok bytes) => pure (parseStreamResponse bytes)
      | some (.error detail) =>
          recordFailure ctx s!"openai-deadline.stream-body.transport: {detail}"
          pure {}
      | none =>
          recordFailure ctx "openai-deadline.stream-body.settle_timeout"
          pure {}
    expect ctx "openai-deadline.stream-body.head_present" bodyResponse.headPresent
    expectNat ctx "openai-deadline.stream-body.status" 200 bodyResponse.status
    expect ctx "openai-deadline.stream-body.chunked"
      (containsSubstr bodyResponse.transferEncoding "chunked")
    expect ctx "openai-deadline.stream-body.first_chunk_delivered"
      (bodyResponse.decoded == holdFixture)
    expect ctx "openai-deadline.stream-body.no_terminal_chunk"
      (!bodyResponse.terminalChunk)
    expect ctx "openai-deadline.stream-body.incomplete" (!bodyResponse.complete)
    expectOpenAIProviderSecretAbsent ctx "openai-deadline.stream-body" bodyResponse.decoded
    expectDispatchedOpenAI ctx "openai-deadline.stream-body" bodyBefore
    checkOpenAIStreamUpstreamRequest ctx "openai-deadline.stream-body"
      (bodyBefore.upstreamRequests + 1) streamBody
    match ← expectLocalRecordDelta ctx "openai-deadline.stream-body" records bodyRecords.size with
    | some record =>
        expect ctx "openai-deadline.stream-body.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-deadline.stream-body.record_model"
          (record.observation.observedModel == some "gpt-synthetic-gateway")
        expect ctx "openai-deadline.stream-body.record_outcome_deadline"
          (record.observation.outcome == .deadline)
        expect ctx "openai-deadline.stream-body.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-deadline.stream-body.record_delivery_deadline"
          (record.delivery == .deadline)
        expect ctx "openai-deadline.stream-body.usage_partial"
          (record.observation.usage.availability == .partial)
        expect ctx "openai-deadline.stream-body.usage_input_known"
          (record.observation.usage.input == .known 5)
        expect ctx "openai-deadline.stream-body.usage_output_known"
          (record.observation.usage.output == .known 4)
    | none => pure ()
    expect ctx "openai-deadline.stream-body.permit_released"
      ((← Exchange.Runner.inFlightCount server.runner) == 0)
    let controlRecords ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
    let controlObserver : Delivery.ExchangeObserver :=
      fun record => controlRecords.modify fun current => current.push record
    withRouteServer ctx (← makeConfigWith ctx {
        exchangeDeadlineMs := 5000
        maxInFlight := 1
        onExchange := some controlObserver }) fun _ controlPort => do
      setScenario ctx "openai-success"
      let controlBefore ← snapshotProviders ctx
      let controlRecordsBefore ← controlRecords.get
      let controlFinite ← exchangeParsedAtPort ctx "openai-deadline.control.finite"
        controlPort (rawOpenAIRequestAtPort ctx controlPort finiteBody) 3000
      assertSuccess ctx "openai-deadline.control.finite" controlFinite successBody
      expectOpenAIProviderSecretAbsent ctx "openai-deadline.control.finite"
        controlFinite.body
      expectDispatchedOpenAI ctx "openai-deadline.control.finite" controlBefore
      checkUpstreamRequest ctx "openai-deadline.control.finite"
        (controlBefore.upstreamRequests + 1) finiteBody
        (expectedPath := "/v1/chat/completions")
        (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
      match ← expectLocalRecordDelta ctx "openai-deadline.control.finite"
          controlRecords controlRecordsBefore.size with
      | some record =>
          expect ctx "openai-deadline.control.finite.record_provider"
            (record.observation.provider == Llm.Deployment.ProviderId.openAI)
          expect ctx "openai-deadline.control.finite.record_success"
            (record.observation.outcome == .success)
          expect ctx "openai-deadline.control.finite.upstream_completed"
            record.upstreamCompleted
          expect ctx "openai-deadline.control.finite.record_delivery"
            (record.delivery == .responseUnconfirmed)
      | none => pure ()
      setScenario ctx "openai-stream-success"
      let streamBefore ← snapshotProviders ctx
      let streamRecordsBefore ← controlRecords.get
      let controlStream ← sendStreamRawAtPort ctx controlPort
        (rawOpenAIRequestAtPort ctx controlPort streamBody)
      assertOpenAIStreamSuccess ctx "openai-deadline.control.stream" controlStream
        streamSuccess (expectedRequestId? := some "synthetic-openai-request-id-stream")
      expectDispatchedOpenAI ctx "openai-deadline.control.stream" streamBefore
      checkOpenAIStreamUpstreamRequest ctx "openai-deadline.control.stream"
        (streamBefore.upstreamRequests + 1) streamBody
      match ← expectLocalRecordDelta ctx "openai-deadline.control.stream"
          controlRecords streamRecordsBefore.size with
      | some record =>
          expect ctx "openai-deadline.control.stream.record_provider"
            (record.observation.provider == Llm.Deployment.ProviderId.openAI)
          expect ctx "openai-deadline.control.stream.record_success"
            (record.observation.outcome == .success)
          expect ctx "openai-deadline.control.stream.upstream_completed"
            record.upstreamCompleted
          expect ctx "openai-deadline.control.stream.record_delivery"
            (record.delivery == .delivered)
      | none => pure ()
  expectNat ctx "openai-deadline.deepseek_lookup_count" scenarioBefore.deepSeekLookups
    (← ctx.lookups.get)
  expectNat ctx "openai-deadline.openai_lookup_count"
    (scenarioBefore.openAILookups + 5) (← ctx.openAILookups.get)
  expectNat ctx "openai-deadline.upstream_request_count"
    (scenarioBefore.upstreamRequests + 5) (← stubRequestCount ctx)

private def scenarioOpenAICapacity (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let body ← bodyFixture ctx "openai_success_chat.json"
  let successBody ← bodyFixture ctx "responses/openai_success.json"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let observer : Delivery.ExchangeObserver :=
    fun record => records.modify fun current => current.push record
  withRouteServer ctx (← makeConfigWith ctx {
      maxInFlight := 1
      exchangeDeadlineMs := 5000
      onExchange := some observer }) fun server port => do
    removeIfExists (ctx.syncDir ++ "/openai-capacity-release")
    setScenario ctx "openai-slow-success"
    let before ← snapshotProviders ctx
    let beforeRecords ← records.get
    let firstTask ← IO.asTask
      (tcpExchangeRaw port (rawOpenAIRequestAtPort ctx port body))
      _root_.Task.Priority.dedicated
    let arrived ← waitForRequestCount ctx (before.upstreamRequests + 1) 2000
    expect ctx "openai-capacity.first_dispatched" arrived
    let secondResponse ← exchangeParsedAtPort ctx "openai-capacity.full" port
      (rawOpenAIRequestAtPort ctx port body) 3000
    assertError ctx "openai-capacity.full" secondResponse 502
      "upstream_failed" "server_error" none
    expectNat ctx "openai-capacity.full.deepseek_lookup_count" before.deepSeekLookups
      (← ctx.lookups.get)
    expectNat ctx "openai-capacity.full.openai_lookup_count"
      (before.openAILookups + 1) (← ctx.openAILookups.get)
    expectNat ctx "openai-capacity.full.upstream_request_count"
      (before.upstreamRequests + 1) (← stubRequestCount ctx)
    expectNat ctx "openai-capacity.full.record_count_delta" 0
      ((← records.get).size - beforeRecords.size)
    expectNat ctx "openai-capacity.full.in_flight_count" 1
      (← Exchange.Runner.inFlightCount server.runner)
    IO.FS.writeFile (ctx.syncDir ++ "/openai-capacity-release") "go\n"
    let firstOutcome ← IO.wait firstTask
    match firstOutcome with
    | .ok (.ok bytes) =>
        assertSuccess ctx "openai-capacity.first_success" (parseResponse bytes) successBody
    | .ok (.error detail) =>
        recordFailure ctx s!"openai-capacity.first_success.transport: {detail}"
    | .error error =>
        recordFailure ctx s!"openai-capacity.first_success.task: {error}"
    match ← expectLocalRecordDelta ctx "openai-capacity.first_success" records
        beforeRecords.size with
    | some record =>
        expect ctx "openai-capacity.first_success.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-capacity.first_success.record_outcome"
          (record.observation.outcome == .success)
        expect ctx "openai-capacity.first_success.upstream_completed"
          record.upstreamCompleted
        expect ctx "openai-capacity.first_success.record_delivery"
          (record.delivery == .responseUnconfirmed)
    | none => pure ()
    checkUpstreamRequest ctx "openai-capacity.first_success"
      (before.upstreamRequests + 1) body (expectedPath := "/v1/chat/completions")
      (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
    let inFlightZero ← waitForCondition
      (do pure ((← Exchange.Runner.inFlightCount server.runner) == 0)) 200
    expect ctx "openai-capacity.first_success.permit_released" inFlightZero
    setScenario ctx "openai-success"
    let controlBefore ← snapshotProviders ctx
    let controlRecords ← records.get
    let controlResponse ← exchangeParsedAtPort ctx "openai-capacity.control" port
      (rawOpenAIRequestAtPort ctx port body) 3000
    assertSuccess ctx "openai-capacity.control" controlResponse successBody
    expectOpenAIProviderSecretAbsent ctx "openai-capacity.control" controlResponse.body
    expectDispatchedOpenAI ctx "openai-capacity.control" controlBefore
    checkUpstreamRequest ctx "openai-capacity.control"
      (controlBefore.upstreamRequests + 1) body
      (expectedPath := "/v1/chat/completions")
      (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
    match ← expectLocalRecordDelta ctx "openai-capacity.control" records
        controlRecords.size with
    | some record =>
        expect ctx "openai-capacity.control.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-capacity.control.record_outcome"
          (record.observation.outcome == .success)
        expect ctx "openai-capacity.control.upstream_completed"
          record.upstreamCompleted
    | none => pure ()
  let stoppedRecords ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let stoppedObserver : Delivery.ExchangeObserver :=
    fun record => stoppedRecords.modify fun current => current.push record
  let stoppedRunner ← Exchange.Runner.new (← makeConfigWith ctx {
    maxInFlight := 1
    exchangeDeadlineMs := 5000
    onExchange := some stoppedObserver })
  let stopReport ← Exchange.Runner.shutdown stoppedRunner
  expect ctx "openai-capacity.stopped_runner.shutdown_complete" stopReport.complete
  let stoppedBefore ← snapshotProviders ctx
  let stoppedRecordsBefore ← stoppedRecords.get
  let refusedFinite ← Exchange.Runner.admitFinite stoppedRunner
  expect ctx "openai-capacity.stopped_runner.finite_admission_refused"
    refusedFinite.isNone
  let refusedStreaming ← Exchange.Runner.admitStreaming stoppedRunner
  expect ctx "openai-capacity.stopped_runner.streaming_admission_refused"
    refusedStreaming.isNone
  expect ctx "openai-capacity.stopped_runner.refuses_reserve"
    (!(← Exchange.Runner.tryReserve stoppedRunner))
  expectNoProviderProviders ctx "openai-capacity.stopped_runner" stoppedBefore
  expectNat ctx "openai-capacity.stopped_runner.record_count_delta" 0
    ((← stoppedRecords.get).size - stoppedRecordsBefore.size)
  expectNat ctx "openai-capacity.stopped_runner.in_flight_count" 0
    (← Exchange.Runner.inFlightCount stoppedRunner)

private def scenarioOpenAIHandoff (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let before ← snapshotProviders ctx
  let t0 : Nat := 1000000000
  let t50 := t0 + 50 * 1000000
  let t100 := t0 + 100 * 1000000
  let t150 := t0 + 150 * 1000000
  let nowRef ← IO.mkRef t0
  let detClock : LeanIn.Runtime.Clock := { ctx.clock with now := nowRef.get }
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let config ← makeConfigWith ctx {
    exchangeDeadlineMs := 600000
    maxInFlight := 2
    maxPendingHandoffs := 2
    handoffDeadlineMs := 100
    clock := some detClock
    onExchange := some (fun record => records.modify fun current => current.push record) }
  let runner ← Exchange.Runner.new config
  let owner ← Handoff.new detClock 100 2
  let testRunner : Exchange.Runner := { runner with handoff := owner }
  let deployments ← match buildDeployments ctx.stubPort with
    | .error error =>
        throw (IO.userError s!"openai-handoff deployment build failed: {reprStr error}")
    | .ok deployments => pure deployments
  let registry ← match Llm.Deployment.DeploymentRegistry.ofList deployments with
    | .error error =>
        throw (IO.userError s!"openai-handoff registry refused: {reprStr error}")
    | .ok registry => pure registry
  let clientConfig : LlmClientLeanin.ClientConfig := {
    deployments := registry
    requestLimits := { maxBodyBytes := maxBodyBytes }
    streamLimits := {}
    finiteMaxResponseBytes := maxResponseBytes
    maxResponseBytes := maxResponseBytes
    credentialStore := makeCredentialStore ctx.lookups ctx.storeMode
    openAICredentialStore := makeOpenAICredentialStore ctx.openAILookups ctx.openAIStoreMode
    hooks := ctx.hooks
    clock := ctx.clock
    caFile := some ctx.caFile
    serverName := none
    connectTimeout := Std.Time.Millisecond.Offset.ofNat 10000
    drainDeadlineMs := 5000 }
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let client := LlmClientLeanin.Client.new executor clientConfig
  let body ← bodyFixture ctx "openai_stream_chat.json"
  let input : Llm.Request.RequestInput := {
    provider := Llm.Deployment.ProviderId.openAI
    operation := .chatCompletions
    body := body
    nativeHeaders := [] }
  setScenario ctx "openai-stream-hold"
  let driver : LeanIn.Task.Async Unit := do
    let openHandle (label : String) :
        LeanIn.Task.Async (Option LlmClientLeanin.ExchangeHandle) := do
      match ← LlmClientLeanin.Client.openExchange client input with
      | .error _ =>
          taskIO (recordFailure ctx (label ++ ".open_error"))
          pure none
      | .ok handle =>
          match ← LlmClientLeanin.ExchangeHandle.head handle with
          | .error _ =>
              taskIO (recordFailure ctx (label ++ ".head_error"))
              pure none
          | .ok head =>
              taskIO (expectNat ctx (label ++ ".head_status") 200 head.status)
              pure (some handle)
    let handleA? ← openHandle "openai-handoff.handle_a"
    let handleB? ← openHandle "openai-handoff.handle_b"
    match handleA?, handleB? with
    | some handleA, some handleB =>
        let exchangeIdA ← taskIO (Exchange.Runner.nextExchangeId runner)
        let exchangeIdB ← taskIO (Exchange.Runner.nextExchangeId runner)
        let ids? ← taskIO do
          let reservedA ← Exchange.Runner.tryReserve runner
          let reservedB ← Exchange.Runner.tryReserve runner
          let reservedThird ← Exchange.Runner.tryReserve runner
          expect ctx "openai-handoff.reserve_a" reservedA
          expect ctx "openai-handoff.reserve_b" reservedB
          expect ctx "openai-handoff.reserve_full" (!reservedThird)
          let clockReadingA ← detClock.now
          expectNat ctx "openai-handoff.clock_t0" t0 clockReadingA
          match ← Handoff.reserve owner with
          | none =>
              recordFailure ctx "openai-handoff.reserve_ticket_a"
              pure none
          | some idA =>
              let depositedA ← Handoff.deposit owner idA exchangeIdA handleA
              expect ctx "openai-handoff.deposit_a" depositedA
              nowRef.set t50
              let clockReadingB ← detClock.now
              expectNat ctx "openai-handoff.clock_t50" t50 clockReadingB
              match ← Handoff.reserve owner with
              | none =>
                  recordFailure ctx "openai-handoff.reserve_ticket_b"
                  pure none
              | some idB =>
                  let depositedB ← Handoff.deposit owner idB exchangeIdB handleB
                  expect ctx "openai-handoff.deposit_b" depositedB
                  expect ctx "openai-handoff.distinct_tickets" (idA != idB)
                  expect ctx "openai-handoff.distinct_exchange_ids"
                    (exchangeIdA != exchangeIdB)
                  pure (some (idA, idB))
        match ids? with
        | none => pure ()
        | some (idA, idB) =>
            let reaped ← taskIO do
              nowRef.set t100
              Handoff.reapExpired owner
            let _ ← taskIO do
              let clockReadingA ← detClock.now
              expectNat ctx "openai-handoff.clock_t100" t100 clockReadingA
              expectNat ctx "openai-handoff.reap_a_count" 1 reaped.length
              match reaped with
              | [entryA] =>
                  expectNat ctx "openai-handoff.reap_a_id" idA entryA.id
                  expectNat ctx "openai-handoff.reap_a_exchange_id" exchangeIdA
                    entryA.exchangeId
                  expect ctx "openai-handoff.reap_a_phase_pending"
                    (entryA.phase == .pending)
                  expectNat ctx "openai-handoff.reap_a_expiry" t100 entryA.expiryNs
              | _ => recordFailure ctx "openai-handoff.reap_a_shape"
              match ← Handoff.claim owner idA with
              | .refused => pure ()
              | _ => recordFailure ctx "openai-handoff.claim_a_refused"
              let reapedAgain ← Handoff.reapExpired owner
              expectNat ctx "openai-handoff.reap_b_live" 0 reapedAgain.length
              match ← Handoff.claim owner idB with
              | .claimed entryB =>
                  expectNat ctx "openai-handoff.claim_b_id" idB entryB.id
                  expectNat ctx "openai-handoff.claim_b_exchange_id" exchangeIdB
                    entryB.exchangeId
                  expect ctx "openai-handoff.claim_b_phase_claimed"
                    (entryB.phase == .claimed)
                  expectNat ctx "openai-handoff.claim_b_expiry" t150 entryB.expiryNs
              | _ => recordFailure ctx "openai-handoff.claim_b_claimed"
              nowRef.set t150
              let reapedAtB ← Handoff.reapExpired owner
              expectNat ctx "openai-handoff.claimed_b_not_reaped" 0 reapedAtB.length
              match ← Handoff.claim owner idB with
              | .refused => pure ()
              | _ => recordFailure ctx "openai-handoff.second_claim_b_refused"
            let _ ← LlmClientLeanin.ExchangeHandle.cancel handleA
            let observationA ← LlmClientLeanin.ExchangeHandle.result handleA
            let _ ← taskIO do
              expect ctx "openai-handoff.a_observation_cancelled"
                (observationA.outcome == .cancelled)
              Exchange.Runner.release testRunner
              Exchange.Runner.emitRecordOnly testRunner exchangeIdA observationA .notRun
              let afterA ← records.get
              expectNat ctx "openai-handoff.a_record_delta" 1 afterA.size
              let aRecords := afterA.filter fun record =>
                record.exchangeId == exchangeIdA
              expectNat ctx "openai-handoff.a_record_count" 1 aRecords.size
              match aRecords.toList with
              | [record] =>
                  expect ctx "openai-handoff.a_record_provider"
                    (record.observation.provider == Llm.Deployment.ProviderId.openAI)
                  expect ctx "openai-handoff.a_record_model"
                    (record.observation.observedModel == none)
                  expect ctx "openai-handoff.a_record_outcome_cancelled"
                    (record.observation.outcome == .cancelled)
                  expect ctx "openai-handoff.a_record_not_completed"
                    (!record.upstreamCompleted)
                  expect ctx "openai-handoff.a_record_delivery_notRun"
                    (record.delivery == .notRun)
              | _ => recordFailure ctx "openai-handoff.a_record_shape"
              let refillA1 ← Exchange.Runner.tryReserve runner
              let refillA2 ← Exchange.Runner.tryReserve runner
              expect ctx "openai-handoff.a_one_release" refillA1
              expect ctx "openai-handoff.a_refill_full" (!refillA2)
              Exchange.Runner.finalizeClaimed testRunner idA exchangeIdA observationA
                .notRun
              let afterFinalizeA ← records.get
              expectNat ctx "openai-handoff.a_finalize_noop_records" 1 afterFinalizeA.size
              let finalizeReserve ← Exchange.Runner.tryReserve runner
              expect ctx "openai-handoff.a_finalize_noop_release" (!finalizeReserve)
            let _ ← LlmClientLeanin.ExchangeHandle.cancel handleB
            let observationB ← LlmClientLeanin.ExchangeHandle.result handleB
            let _ ← taskIO do
              expect ctx "openai-handoff.b_observation_cancelled"
                (observationB.outcome == .cancelled)
              let beforeB ← records.get
              expectNat ctx "openai-handoff.b_records_before_finalize" 1 beforeB.size
              Exchange.Runner.finalizeClaimed testRunner idB exchangeIdB observationB
                .closedEarly
              let afterB ← records.get
              expectNat ctx "openai-handoff.b_record_delta" 1
                (afterB.size - beforeB.size)
              let bRecords := afterB.filter fun record =>
                record.exchangeId == exchangeIdB
              expectNat ctx "openai-handoff.b_record_count" 1 bRecords.size
              match bRecords.toList with
              | [record] =>
                  expect ctx "openai-handoff.b_record_provider"
                    (record.observation.provider == Llm.Deployment.ProviderId.openAI)
                  expect ctx "openai-handoff.b_record_model"
                    (record.observation.observedModel == none)
                  expect ctx "openai-handoff.b_record_outcome_cancelled"
                    (record.observation.outcome == .cancelled)
                  expect ctx "openai-handoff.b_record_not_completed"
                    (!record.upstreamCompleted)
                  expect ctx "openai-handoff.b_record_delivery_closedEarly"
                    (record.delivery == .closedEarly)
              | _ => recordFailure ctx "openai-handoff.b_record_shape"
              let ids := afterB.toList.map fun record => record.exchangeId
              expectNat ctx "openai-handoff.two_distinct_exchange_ids" 2
                ids.eraseDups.length
              let refillB1 ← Exchange.Runner.tryReserve runner
              let refillB2 ← Exchange.Runner.tryReserve runner
              expect ctx "openai-handoff.b_one_release" refillB1
              expect ctx "openai-handoff.b_refill_full" (!refillB2)
              Exchange.Runner.finalizeClaimed testRunner idA exchangeIdA observationA
                .notRun
              Exchange.Runner.finalizeClaimed testRunner idB exchangeIdB observationB
                .closedEarly
              let afterRepeat ← records.get
              expectNat ctx "openai-handoff.repeat_finalize_records" 2
                afterRepeat.size
              let repeatReserve ← Exchange.Runner.tryReserve runner
              expect ctx "openai-handoff.repeat_finalize_no_release" (!repeatReserve)
            let _ ← taskIO (Exchange.Runner.shutdown runner)
            let _ ← taskIO do
              let afterShutdown ← records.get
              expectNat ctx "openai-handoff.shutdown_records" 2 afterShutdown.size
    | _, _ => pure ()
  let _ ← LeanIn.Runtime.runCarriers executor 1 driver
  let finalRecords ← records.get
  expectNat ctx "openai-handoff.final_records" 2 finalRecords.size
  expectNat ctx "openai-handoff.deepseek_lookup_count" before.deepSeekLookups
    (← ctx.lookups.get)
  expectNat ctx "openai-handoff.openai_lookup_count" (before.openAILookups + 2)
    (← ctx.openAILookups.get)
  expectNat ctx "openai-handoff.upstream_request_count" (before.upstreamRequests + 2)
    (← stubRequestCount ctx)

private def scenarioOpenAIStreamLateClaim (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let offset ← IO.mkRef (0 : Nat)
  let step ← IO.mkRef (1000000000 : Nat)
  let base := ctx.clock
  let jumping : LeanIn.Runtime.Clock := {
    base with
    now := do
      let increment ← step.get
      offset.modify fun current => current + increment
      let currentOffset ← offset.get
      let live ← base.now
      pure (live + currentOffset)
  }
  let config ← makeConfigWith ctx {
    exchangeDeadlineMs := 600000
    maxInFlight := 1
    maxPendingHandoffs := 1
    handoffDeadlineMs := 100
    clock := some jumping
    onExchange := some (fun record => records.modify fun current => current.push record) }
  withRouteServer ctx config fun server port => do
    setScenario ctx "openai-stream-late-claim"
    let body ← bodyFixture ctx "openai_stream_chat.json"
    let before ← snapshotProviders ctx
    let beforeRecords ← records.get
    let request := rawOpenAIRequestAtPort ctx port body
    match ← tcpExchangeRawBounded port request 4000 with
    | none =>
        recordFailure ctx "openai-stream-late-claim.settle_timeout"
    | some (.error detail) =>
        recordFailure ctx s!"openai-stream-late-claim.transport: {detail}"
    | some (.ok bytes) =>
        let response := parseStreamResponse bytes
        expectNat ctx "openai-stream-late-claim.status" 200 response.status
        expect ctx "openai-stream-late-claim.head_present" response.headPresent
        expect ctx "openai-stream-late-claim.chunked"
          (containsSubstr response.transferEncoding "chunked")
        expect ctx "openai-stream-late-claim.decoded_empty" response.decoded.isEmpty
        expect ctx "openai-stream-late-claim.no_terminal_chunk" (!response.terminalChunk)
        expect ctx "openai-stream-late-claim.incomplete" (!response.complete)
    match ← expectLocalRecordDelta ctx "openai-stream-late-claim" records
        beforeRecords.size with
    | some record =>
        expect ctx "openai-stream-late-claim.delivery_notRun"
          (record.delivery == .notRun)
        expect ctx "openai-stream-late-claim.observation_cancelled"
          (record.observation.outcome == .cancelled)
        expect ctx "openai-stream-late-claim.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-stream-late-claim.usage_unknown"
          (record.observation.usage.availability == .unknown)
        expect ctx "openai-stream-late-claim.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-stream-late-claim.record_model"
          (record.observation.observedModel == none)
    | none => pure ()
    expectDispatchedOpenAI ctx "openai-stream-late-claim" before
    checkOpenAIStreamUpstreamRequest ctx "openai-stream-late-claim"
      (before.upstreamRequests + 1) body
    expect ctx "openai-stream-late-claim.upstream_closed"
      (← waitForStubField ctx (before.upstreamRequests + 1) "peer_closed" "true" 400)
    let permitReleased ← waitForCondition
      (do pure ((← Exchange.Runner.inFlightCount server.runner) == 0)) 300
    expect ctx "openai-stream-late-claim.permit_released" permitReleased
    expectNat ctx "openai-stream-late-claim.single_upstream_request"
      (before.upstreamRequests + 1) (← stubRequestCount ctx)
    step.set 0
    setScenario ctx "openai-stream-success"
    let fixture ← bodyFixture ctx "responses/openai_stream_success.sse"
    let secondBefore ← snapshotProviders ctx
    let secondRecords ← records.get
    let secondResponse ← sendStreamRawAtPort ctx port
      (rawOpenAIRequestAtPort ctx port body)
    assertOpenAIStreamSuccess ctx "openai-stream-late-claim.subsequent" secondResponse
      fixture (expectedRequestId? := some "synthetic-openai-request-id-stream")
    expectDispatchedOpenAI ctx "openai-stream-late-claim.subsequent" secondBefore
    checkOpenAIStreamUpstreamRequest ctx "openai-stream-late-claim.subsequent"
      (secondBefore.upstreamRequests + 1) body
    match ← expectLocalRecordDelta ctx "openai-stream-late-claim.subsequent"
        records secondRecords.size with
    | some record =>
        expect ctx "openai-stream-late-claim.subsequent.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-stream-late-claim.subsequent.record_success"
          (record.observation.outcome == .success)
        expect ctx "openai-stream-late-claim.subsequent.upstream_completed"
          record.upstreamCompleted
        expect ctx "openai-stream-late-claim.subsequent.record_delivery"
          (record.delivery == .delivered)
    | none => pure ()
    let finalRecords ← records.get
    expectNat ctx "openai-stream-late-claim.final_record_count" 2 finalRecords.size
    let ids := finalRecords.toList.map fun record => record.exchangeId
    expectNat ctx "openai-stream-late-claim.distinct_exchange_ids" 2
      ids.eraseDups.length
    expectNat ctx "openai-stream-late-claim.final_upstream_requests"
      (before.upstreamRequests + 2) (← stubRequestCount ctx)
    expectNat ctx "openai-stream-late-claim.final_openai_lookups"
      (before.openAILookups + 2) (← ctx.openAILookups.get)
    expectNat ctx "openai-stream-late-claim.final_deepseek_lookups"
      before.deepSeekLookups (← ctx.lookups.get)

private def scenarioOpenAIStreamEarlyClose (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let holdFixture ← bodyFixture ctx "responses/openai_stream_hold.sse"
  let fixture ← bodyFixture ctx "responses/openai_stream_success.sse"
  let body ← bodyFixture ctx "openai_stream_chat.json"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let observer : Delivery.ExchangeObserver :=
    fun record => records.modify fun current => current.push record
  withRouteServer ctx (← makeConfigWith ctx {
      exchangeDeadlineMs := 5000
      maxInFlight := 1
      onExchange := some observer }) fun server port => do
    setScenario ctx "openai-stream-hold"
    let before ← snapshotProviders ctx
    let beforeRecords ← records.get
    let request := rawOpenAIRequestAtPort ctx port body
    match ← tcpIncrementalRawBounded port request
        (fun decoded => decoded == holdFixture) (pure ()) true 4000 with
    | some (.ok bytes) =>
        let response := parseStreamResponse bytes
        expect ctx "openai-stream-early-close.head_present" response.headPresent
        expectNat ctx "openai-stream-early-close.status" 200 response.status
        expect ctx "openai-stream-early-close.chunked"
          (containsSubstr response.transferEncoding "chunked")
        expect ctx "openai-stream-early-close.prefix_delivered"
          (response.decoded == holdFixture)
        expect ctx "openai-stream-early-close.no_terminal_chunk" (!response.terminalChunk)
        expect ctx "openai-stream-early-close.incomplete" (!response.complete)
        expectOpenAIProviderSecretAbsent ctx "openai-stream-early-close" response.decoded
    | some (.error detail) =>
        recordFailure ctx s!"openai-stream-early-close.transport: {detail}"
    | none => recordFailure ctx "openai-stream-early-close.settle_timeout"
    match ← expectLocalRecordDelta ctx "openai-stream-early-close" records
        beforeRecords.size with
    | some record =>
        expect ctx "openai-stream-early-close.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-stream-early-close.record_model"
          (record.observation.observedModel == some "gpt-synthetic-gateway")
        expect ctx "openai-stream-early-close.observation_cancelled"
          (record.observation.outcome == .cancelled)
        expect ctx "openai-stream-early-close.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-stream-early-close.delivery_closed_early"
          (record.delivery == .closedEarly)
        expect ctx "openai-stream-early-close.usage_partial"
          (record.observation.usage.availability == .partial)
        expect ctx "openai-stream-early-close.usage_input_known"
          (record.observation.usage.input == .known 5)
        expect ctx "openai-stream-early-close.usage_output_known"
          (record.observation.usage.output == .known 4)
        expect ctx "openai-stream-early-close.usage_total_known"
          (record.observation.usage.totalReported == .known 9)
        expectNat ctx "openai-stream-early-close.sse_events" 1
          record.observation.sseEvents
    | none => pure ()
    expectDispatchedOpenAI ctx "openai-stream-early-close" before
    checkOpenAIStreamUpstreamRequest ctx "openai-stream-early-close"
      (before.upstreamRequests + 1) body
    expect ctx "openai-stream-early-close.upstream_closed_once"
      (← waitForStubField ctx (before.upstreamRequests + 1) "peer_closed" "true" 400)
    expectEq ctx "openai-stream-early-close.upstream_stub_never_ended" "false"
      (← stubField ctx (before.upstreamRequests + 1) "stub_ended")
    let permitReleased ← waitForCondition
      (do pure ((← Exchange.Runner.inFlightCount server.runner) == 0)) 300
    expect ctx "openai-stream-early-close.permit_released" permitReleased
    IO.sleep 120
    expectNat ctx "openai-stream-early-close.single_record" 1 (← records.get).size
    expectNat ctx "openai-stream-early-close.single_upstream_request"
      (before.upstreamRequests + 1) (← stubRequestCount ctx)
    setScenario ctx "openai-stream-success"
    let controlBefore ← snapshotProviders ctx
    let controlRecords ← records.get
    let controlResponse ← sendStreamRawAtPort ctx port
      (rawOpenAIRequestAtPort ctx port body)
    assertOpenAIStreamSuccess ctx "openai-stream-early-close.control" controlResponse
      fixture (expectedRequestId? := some "synthetic-openai-request-id-stream")
    expectDispatchedOpenAI ctx "openai-stream-early-close.control" controlBefore
    checkOpenAIStreamUpstreamRequest ctx "openai-stream-early-close.control"
      (controlBefore.upstreamRequests + 1) body
    match ← expectLocalRecordDelta ctx "openai-stream-early-close.control"
        records controlRecords.size with
    | some record =>
        expect ctx "openai-stream-early-close.control.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-stream-early-close.control.observation_success"
          (record.observation.outcome == .success)
        expect ctx "openai-stream-early-close.control.upstream_completed"
          record.upstreamCompleted
        expect ctx "openai-stream-early-close.control.delivery_delivered"
          (record.delivery == .delivered)
    | none => pure ()
    expect ctx "openai-stream-early-close.control.permit_released"
      ((← Exchange.Runner.inFlightCount server.runner) == 0)

private def scenarioOpenAIStreamSibling (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let peerPath := ctx.fixturesDir ++ "/../stream-peer.bun.js"
  for name in ["osib-a-request", "osib-a-head-release", "osib-b-release",
      "osib-b-first-chunk", "osib-a-reset", "osib-b-capture",
      "osib-b-first-chunk-sent"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  withRouteServer ctx (← makeConfigWith ctx {
      exchangeDeadlineMs := 5000
      maxInFlight := 2
      handoffDeadlineMs := 150
      maxPendingHandoffs := 4
      onExchange := some (fun record =>
        records.modify fun current => current.push record) }) fun _server port => do
    setScenario ctx "openai-stream-sibling"
    let chatBody ← bodyFixture ctx "openai_stream_chat.json"
    let siblingBody ← bodyFixture ctx "openai_stream_chat_sibling.json"
    let streamFixture ← bodyFixture ctx "responses/openai_stream_success.sse"
    let before ← snapshotProviders ctx
    let child ← IO.Process.spawn
      { cmd := "bun"
        args := #[peerPath, "openai-sibling", toString port, ctx.fixturesDir,
          ctx.syncDir, openAIChatCompletionsPath]
        stdout := .inherit
        stderr := .inherit }
    let firstObserved ← waitForPath (ctx.syncDir ++ "/osib-b-first-chunk") 800
    expect ctx "openai-stream-sibling.b_first_chunk_observed" firstObserved
    expectNat ctx "openai-stream-sibling.records_before_a_reset" 0
      (← records.get).size
    let resetObserved ← waitForPath (ctx.syncDir ++ "/osib-a-reset") 800
    expect ctx "openai-stream-sibling.a_reset_observed" resetObserved
    let aReaped ← waitForCondition (do
        let current ← records.get
        pure (current.any fun record => record.delivery == .notRun)) 800
    expect ctx "openai-stream-sibling.a_reaped" aReaped
    let recordsAfterA ← records.get
    expectNat ctx "openai-stream-sibling.record_count_after_a" 1 recordsAfterA.size
    match recordsAfterA.toList with
    | [aRecord] =>
        expect ctx "openai-stream-sibling.a_delivery_notRun"
          (aRecord.delivery == .notRun)
        expect ctx "openai-stream-sibling.a_upstream_not_completed"
          (!aRecord.upstreamCompleted)
        expect ctx "openai-stream-sibling.a_observation_cancelled"
          (aRecord.observation.outcome == .cancelled)
        expect ctx "openai-stream-sibling.a_record_provider"
          (aRecord.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-stream-sibling.a_record_model"
          (aRecord.observation.observedModel == none)
    | _ => recordFailure ctx "openai-stream-sibling.a_record_shape"
    expectNat ctx "openai-stream-sibling.stub_requests_after_a" (before.upstreamRequests + 2)
      (← stubRequestCount ctx)
    expectEq ctx "openai-stream-sibling.b_upstream_not_ended_before_release" "false"
      (← stubField ctx (before.upstreamRequests + 1) "stub_ended")
    expectEq ctx "openai-stream-sibling.b_upstream_not_closed_before_release" "false"
      (← stubField ctx (before.upstreamRequests + 1) "peer_closed")
    setScenario ctx "openai-stream-success"
    let cBefore ← snapshotProviders ctx
    let cRecords ← records.get
    let cResponse ← sendStreamRawAtPort ctx port
      (rawOpenAIRequestAtPort ctx port chatBody)
    assertOpenAIStreamSuccess ctx "openai-stream-sibling.c" cResponse streamFixture
      (expectedRequestId? := some "synthetic-openai-request-id-stream")
    expectDispatchedOpenAI ctx "openai-stream-sibling.c" cBefore
    checkOpenAIStreamUpstreamRequest ctx "openai-stream-sibling.c"
      (cBefore.upstreamRequests + 1) chatBody
    match ← expectLocalRecordDelta ctx "openai-stream-sibling.c" records
        cRecords.size with
    | some record =>
        expect ctx "openai-stream-sibling.c_record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-stream-sibling.c_record_success"
          (record.observation.outcome == .success)
        expect ctx "openai-stream-sibling.c_upstream_completed"
          record.upstreamCompleted
        expect ctx "openai-stream-sibling.c_record_delivery"
          (record.delivery == .delivered)
    | none => pure ()
    let recordsAfterC ← records.get
    expectNat ctx "openai-stream-sibling.record_count_after_c" 2 recordsAfterC.size
    expectEq ctx "openai-stream-sibling.b_upstream_still_not_ended" "false"
      (← stubField ctx (before.upstreamRequests + 1) "stub_ended")
    IO.FS.writeFile (ctx.syncDir ++ "/osib-b-release") "release\n"
    let peerExit ← child.wait
    expect ctx "openai-stream-sibling.peer_exit_zero" (peerExit == 0)
    match ← readPeerCapture (ctx.syncDir ++ "/osib-b-capture") with
    | some bytes =>
        let parsed := parseStreamResponse bytes
        assertOpenAIStreamSuccess ctx "openai-stream-sibling.b" parsed streamFixture
          (expectedRequestId? := some "synthetic-openai-request-id-sibling")
    | none => recordFailure ctx "openai-stream-sibling.b_capture_missing"
    let bRecords ← records.get
    expectNat ctx "openai-stream-sibling.record_count_after_b" 3 bRecords.size
    let cancelledRecords := bRecords.filter fun record =>
      record.delivery == .notRun
    let deliveredRecords := bRecords.filter fun record =>
      record.delivery == .delivered
    expectNat ctx "openai-stream-sibling.cancelled_record_count" 1
      cancelledRecords.size
    expectNat ctx "openai-stream-sibling.delivered_record_count" 2
      deliveredRecords.size
    expect ctx "openai-stream-sibling.delivered_records_success"
      (deliveredRecords.all fun record =>
        record.observation.provider == Llm.Deployment.ProviderId.openAI &&
          record.observation.observedModel == some "gpt-synthetic-gateway" &&
          record.observation.outcome == .success && record.upstreamCompleted &&
          record.observation.usage.availability == .complete &&
          record.observation.usage.input == .known 13 &&
          record.observation.usage.output == .known 5)
    let ids := bRecords.toList.map fun record => record.exchangeId
    expectNat ctx "openai-stream-sibling.distinct_exchange_ids" 3
      ids.eraseDups.length
    setScenario ctx "openai-stream-success"
    let dBefore ← snapshotProviders ctx
    let dRecords ← records.get
    let dResponse ← sendStreamRawAtPort ctx port
      (rawOpenAIRequestAtPort ctx port chatBody)
    assertOpenAIStreamSuccess ctx "openai-stream-sibling.d" dResponse streamFixture
      (expectedRequestId? := some "synthetic-openai-request-id-stream")
    expectDispatchedOpenAI ctx "openai-stream-sibling.d" dBefore
    checkOpenAIStreamUpstreamRequest ctx "openai-stream-sibling.d"
      (dBefore.upstreamRequests + 1) chatBody
    match ← expectLocalRecordDelta ctx "openai-stream-sibling.d" records
        dRecords.size with
    | some record =>
        expect ctx "openai-stream-sibling.d_record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-stream-sibling.d_record_success"
          (record.observation.outcome == .success)
        expect ctx "openai-stream-sibling.d_delivery_delivered"
          (record.delivery == .delivered)
    | none => pure ()
    let finalRecords ← records.get
    expectNat ctx "openai-stream-sibling.final_record_count" 4 finalRecords.size
    let finalDelivered := finalRecords.filter fun record =>
      record.delivery == .delivered
    expectNat ctx "openai-stream-sibling.final_delivered_count" 3 finalDelivered.size
    let finalIds := finalRecords.toList.map fun record => record.exchangeId
    expectNat ctx "openai-stream-sibling.final_distinct_exchange_ids" 4
      finalIds.eraseDups.length
    expectNat ctx "openai-stream-sibling.deepseek_lookup_count"
      before.deepSeekLookups (← ctx.lookups.get)
    expectNat ctx "openai-stream-sibling.openai_lookup_count"
      (before.openAILookups + 4) (← ctx.openAILookups.get)
    expectNat ctx "openai-stream-sibling.upstream_request_count"
      (before.upstreamRequests + 4) (← stubRequestCount ctx)
    let firstBody ← requestBody ctx (before.upstreamRequests + 1)
    let secondBody ← requestBody ctx (before.upstreamRequests + 2)
    expect ctx "openai-stream-sibling.first_request_is_b"
      (firstBody == some chatBody)
    expect ctx "openai-stream-sibling.second_request_is_a"
      (secondBody == some siblingBody)
    checkOpenAIStreamUpstreamRequest ctx "openai-stream-sibling.b_request"
      (before.upstreamRequests + 1) chatBody
    checkOpenAIStreamUpstreamRequest ctx "openai-stream-sibling.a_request"
      (before.upstreamRequests + 2) siblingBody
    checkOpenAIStreamUpstreamRequest ctx "openai-stream-sibling.c_request"
      (before.upstreamRequests + 3) chatBody
    checkOpenAIStreamUpstreamRequest ctx "openai-stream-sibling.d_request"
      (before.upstreamRequests + 4) chatBody

private def scenarioOpenAIBoundedShutdown (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let holdFixture ← bodyFixture ctx "responses/openai_stream_hold.sse"
  let finiteBody ← bodyFixture ctx "openai_success_chat.json"
  let streamBody ← bodyFixture ctx "openai_stream_chat.json"
  for name in ["openai-shutdown-role", "openai-shutdown-finite-request",
      "openai-shutdown-claimed-request", "openai-shutdown-claimed-first-chunk-sent",
      "openai-shutdown-observed-first-chunk", "openai-release-finite"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  let config ← makeShutdownConfigWith ctx {
    maxInFlight := 2
    exchangeDeadlineMs := 30000
    handoffDeadlineMs := 5000
    maxPendingHandoffs := 4
    onExchange := some (fun record => records.modify fun current => current.push record) } 3000
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  let before ← snapshotProviders ctx
  let obsBefore ← observeLane server
  checkLaneOwnership ctx "openai-shutdown.before" obsBefore
  expectLaneCounts ctx "openai-shutdown.before" 0 2 obsBefore
  setScenario ctx "openai-shutdown-phases"
  IO.FS.writeFile (ctx.syncDir ++ "/openai-shutdown-role") "finite\n"
  let finiteTask ← IO.asTask
    (tcpExchangeRaw port (rawOpenAIRequestAtPort ctx port finiteBody))
    _root_.Task.Priority.dedicated
  let finiteArrived ← waitForRequestCount ctx (before.upstreamRequests + 1) 2000
  expect ctx "openai-shutdown.finite_dispatched" finiteArrived
  let finiteReady ← waitForPath (ctx.syncDir ++ "/openai-shutdown-finite-request") 800
  expect ctx "openai-shutdown.finite_ready" finiteReady
  IO.FS.writeFile (ctx.syncDir ++ "/openai-shutdown-role") "claimed\n"
  let claimedTask ← IO.asTask
    (tcpIncrementalRaw port (rawOpenAIRequestAtPort ctx port streamBody)
      (fun decoded => decoded == holdFixture)
      (IO.FS.writeFile (ctx.syncDir ++ "/openai-shutdown-observed-first-chunk")
        "observed\n")
      false)
    _root_.Task.Priority.dedicated
  let claimedArrived ← waitForRequestCount ctx (before.upstreamRequests + 2) 2000
  expect ctx "openai-shutdown.claimed_dispatched" claimedArrived
  let claimedReady ← waitForPath (ctx.syncDir ++ "/openai-shutdown-claimed-request") 800
  expect ctx "openai-shutdown.claimed_ready" claimedReady
  let claimedChunkSent ← waitForPath
    (ctx.syncDir ++ "/openai-shutdown-claimed-first-chunk-sent") 800
  expect ctx "openai-shutdown.claimed_first_chunk_sent" claimedChunkSent
  let claimedObserved ← waitForPath
    (ctx.syncDir ++ "/openai-shutdown-observed-first-chunk") 800
  expect ctx "openai-shutdown.claimed_first_chunk_observed" claimedObserved
  expectNat ctx "openai-shutdown.admitted_before_stop" 2
    (← Exchange.Runner.inFlightCount server.runner)
  let obsDuring ← observeLane server
  checkLaneOwnership ctx "openai-shutdown.during" obsDuring
  expectLaneCounts ctx "openai-shutdown.during" 2 2 obsDuring
  expectLaneCarrierStability ctx "openai-shutdown.before_during" obsBefore obsDuring
  let stopTask ← IO.asTask (server.stop) _root_.Task.Priority.dedicated
  let stopOutcome ← waitTaskBounded stopTask 8000
  match stopOutcome with
  | none => recordFailure ctx "openai-shutdown.stop_watchdog_expired"
  | some (.error taskError) =>
      recordFailure ctx s!"openai-shutdown.stop_task_error: {taskError}"
  | some (.ok (.error stopError)) =>
      recordFailure ctx s!"openai-shutdown.stop_error: {stopError}"
  | some (.ok (.ok ())) => pure ()
  expect ctx "openai-shutdown.stop_returned"
    (match stopOutcome with
     | some (.ok (.ok ())) => true
     | _ => false)
  expectNat ctx "openai-shutdown.in_flight_after_stop" 0
    (← Exchange.Runner.inFlightCount server.runner)
  expectNat ctx "openai-shutdown.active_after_stop" 0
    (← Exchange.Runner.activeExchangeCount server.runner)
  expect ctx "openai-shutdown.registry_empty_after_stop"
    ((← Exchange.Runner.shutdownRemainingIds server.runner) == [])
  expect ctx "openai-shutdown.shutdown_incomplete_false"
    (!(← Exchange.Runner.shutdownIncomplete server.runner))
  let settled ← waitForCondition (do pure ((← records.get).size >= 2)) 400
  expect ctx "openai-shutdown.records_settled" settled
  IO.sleep 150
  let finalRecords ← records.get
  expectNat ctx "openai-shutdown.record_count" 2 finalRecords.size
  let finiteRecords := finalRecords.filter fun record =>
    record.delivery == .responseUnconfirmed
  let claimedRecords := finalRecords.filter fun record =>
    record.delivery == .closedEarly
  match finiteRecords.toList, claimedRecords.toList with
  | [finiteRec], [claimedRec] =>
      expect ctx "openai-shutdown.finite_record_cancelled"
        (finiteRec.observation.provider == Llm.Deployment.ProviderId.openAI &&
          finiteRec.observation.observedModel == none &&
          finiteRec.observation.outcome == .cancelled && !finiteRec.upstreamCompleted)
      expect ctx "openai-shutdown.claimed_record_cancelled"
        (claimedRec.observation.provider == Llm.Deployment.ProviderId.openAI &&
          claimedRec.observation.observedModel == some "gpt-synthetic-gateway" &&
          claimedRec.observation.outcome == .cancelled && !claimedRec.upstreamCompleted)
      expect ctx "openai-shutdown.distinct_exchange_ids"
        (finiteRec.exchangeId != claimedRec.exchangeId)
  | _, _ => recordFailure ctx "openai-shutdown.record_shape"
  let anyUpstreamClosed (number : Nat) : IO Bool := do
    let peerClosed ← stubField ctx number "peer_closed"
    let stubEnded ← stubField ctx number "stub_ended"
    pure (peerClosed == "true" || stubEnded == "true")
  let allUpstreamClosed ← waitForCondition (do
    let first ← anyUpstreamClosed (before.upstreamRequests + 1)
    let second ← anyUpstreamClosed (before.upstreamRequests + 2)
    pure (first && second)) 600
  expect ctx "openai-shutdown.upstream_all_closed" allUpstreamClosed
  expectNat ctx "openai-shutdown.upstream_request_count"
    (before.upstreamRequests + 2) (← stubRequestCount ctx)
  checkUpstreamRequest ctx "openai-shutdown.finite_request"
    (before.upstreamRequests + 1) finiteBody (expectedPath := "/v1/chat/completions")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
  checkOpenAIStreamUpstreamRequest ctx "openai-shutdown.claimed_request"
    (before.upstreamRequests + 2) streamBody
  expectNat ctx "openai-shutdown.deepseek_lookup_count" before.deepSeekLookups
    (← ctx.lookups.get)
  expectNat ctx "openai-shutdown.openai_lookup_count" (before.openAILookups + 2)
    (← ctx.openAILookups.get)
  let secondShutdownOk ← try
      let _ ← Exchange.Runner.shutdown server.runner
      pure true
    catch error =>
      recordFailure ctx s!"openai-shutdown.second_shutdown_error: {error}"
      pure false
  expect ctx "openai-shutdown.second_shutdown_ok" secondShutdownOk
  IO.sleep 150
  expectNat ctx "openai-shutdown.records_after_second_shutdown" 2
    (← records.get).size
  expectNat ctx "openai-shutdown.in_flight_after_second_shutdown" 0
    (← Exchange.Runner.inFlightCount server.runner)
  expectNat ctx "openai-shutdown.upstream_requests_after_second_shutdown"
    (before.upstreamRequests + 2) (← stubRequestCount ctx)
  IO.FS.writeFile (ctx.syncDir ++ "/openai-release-finite") "release\n"
  let _ ← waitTaskBounded finiteTask 2000
  let _ ← waitTaskBounded claimedTask 2000

private def scenarioOpenAIBoundedShutdownIncomplete (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let runnerRecords ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let runnerConfig ← makeShutdownConfigWith ctx {
    maxInFlight := 2
    exchangeDeadlineMs := 30000
    onExchange := some (fun record =>
      runnerRecords.modify fun current => current.push record) } 50
  let runner ← Exchange.Runner.new runnerConfig
  match ← Exchange.Runner.admitFinite runner with
  | none => recordFailure ctx "openai-shutdown-incomplete.runner.admit_failed"
  | some id =>
      expect ctx "openai-shutdown-incomplete.runner.admission_active_before"
        (← Exchange.Runner.admissionActive runner id)
      let shutdownTask ← IO.asTask (Exchange.Runner.shutdown runner)
        _root_.Task.Priority.dedicated
      match ← waitTaskBounded shutdownTask 2000 with
      | none =>
          recordFailure ctx "openai-shutdown-incomplete.runner.shutdown_watchdog"
      | some (.error taskError) =>
          recordFailure ctx s!"openai-shutdown-incomplete.runner.task_error: {taskError}"
      | some (.ok report) =>
          expect ctx "openai-shutdown-incomplete.runner.report_incomplete"
            (!report.complete)
          expect ctx "openai-shutdown-incomplete.runner.remaining_is_admitted"
            (report.remaining == [id])
          expectNat ctx "openai-shutdown-incomplete.runner.remaining_count" 1
            report.remainingCount
          let diagnostic := Exchange.ShutdownReport.diagnostic report
          expect ctx "openai-shutdown-incomplete.runner.diagnostic_names_incomplete"
            (containsSubstr diagnostic "incomplete gateway shutdown")
          expect ctx "openai-shutdown-incomplete.runner.diagnostic_names_count"
            (containsSubstr diagnostic "1")
          expect ctx "openai-shutdown-incomplete.runner.diagnostic_names_id"
            (containsSubstr diagnostic (toString id))
          expect ctx "openai-shutdown-incomplete.runner.diagnostic_bounded"
            (!diagnostic.isEmpty && diagnostic.length < 512)
          expect ctx "openai-shutdown-incomplete.runner.last_report_matches"
            (match ← Exchange.Runner.lastShutdownReport runner with
             | some stored =>
                 stored.complete == report.complete &&
                   stored.remaining == report.remaining
             | none => false)
          expect ctx "openai-shutdown-incomplete.runner.shutdown_incomplete"
            (← Exchange.Runner.shutdownIncomplete runner)
          expectNat ctx "openai-shutdown-incomplete.runner.incomplete_count" 1
            (← Exchange.Runner.shutdownIncompleteCount runner)
          expect ctx "openai-shutdown-incomplete.runner.remaining_ids"
            ((← Exchange.Runner.shutdownRemainingIds runner) == [id])
          expect ctx "openai-shutdown-incomplete.runner.admission_active"
            (← Exchange.Runner.admissionActive runner id)
          expectNat ctx "openai-shutdown-incomplete.runner.in_flight" 1
            (← Exchange.Runner.inFlightCount runner)
          expectNat ctx "openai-shutdown-incomplete.runner.record_count" 0
            (← runnerRecords.get).size
      try
        Exchange.Runner.settleAdmittedNoObservation runner id
        let _ ← Exchange.Runner.shutdown runner
        pure ()
      catch _ => pure ()
  let routeRecords ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let routeConfig ← makeShutdownConfigWith ctx {
    maxInFlight := 2
    exchangeDeadlineMs := 30000
    onExchange := some (fun record =>
      routeRecords.modify fun current => current.push record) } 50
  let server ← Route.start routeConfig 0 2
  match ← Exchange.Runner.admitStreaming server.runner with
  | none => recordFailure ctx "openai-shutdown-incomplete.route.admit_failed"
  | some id =>
      expect ctx "openai-shutdown-incomplete.route.admission_active_before"
        (← Exchange.Runner.admissionActive server.runner id)
      let stopTask ← IO.asTask (server.stop) _root_.Task.Priority.dedicated
      match ← waitTaskBounded stopTask 3000 with
      | none => recordFailure ctx "openai-shutdown-incomplete.route.stop_watchdog"
      | some (.error taskError) =>
          recordFailure ctx s!"openai-shutdown-incomplete.route.task_error: {taskError}"
      | some (.ok (.ok ())) =>
          recordFailure ctx "openai-shutdown-incomplete.route.stop_returned_ok"
      | some (.ok (.error (.userError message))) =>
          expect ctx "openai-shutdown-incomplete.route.message_names_incomplete"
            (containsSubstr message "incomplete gateway shutdown")
          expect ctx "openai-shutdown-incomplete.route.message_names_count"
            (containsSubstr message "1")
          expect ctx "openai-shutdown-incomplete.route.message_names_id"
            (containsSubstr message (toString id))
      | some (.ok (.error stopError)) =>
          recordFailure ctx
            s!"openai-shutdown-incomplete.route.unexpected_error: {stopError}"
      match ← Route.GatewayServer.lastShutdownReport server with
      | some report =>
          expect ctx "openai-shutdown-incomplete.route.report_incomplete"
            (!report.complete)
          expect ctx "openai-shutdown-incomplete.route.remaining_is_admitted"
            (report.remaining == [id])
          expectNat ctx "openai-shutdown-incomplete.route.remaining_count" 1
            report.remainingCount
      | none => recordFailure ctx "openai-shutdown-incomplete.route.last_report_missing"
      expect ctx "openai-shutdown-incomplete.route.shutdown_incomplete"
        (← Route.GatewayServer.shutdownIncomplete server)
      expectNat ctx "openai-shutdown-incomplete.route.incomplete_count" 1
        (← Route.GatewayServer.shutdownIncompleteCount server)
      expect ctx "openai-shutdown-incomplete.route.remaining_ids"
        ((← Route.GatewayServer.shutdownRemainingIds server) == [id])
      expect ctx "openai-shutdown-incomplete.route.admission_active"
        (← Exchange.Runner.admissionActive server.runner id)
      expectNat ctx "openai-shutdown-incomplete.route.in_flight" 1
        (← Exchange.Runner.inFlightCount server.runner)
      expectNat ctx "openai-shutdown-incomplete.route.record_count" 0
        (← routeRecords.get).size
      try
        Exchange.Runner.settleAdmittedNoObservation server.runner id
        let _ ← Exchange.Runner.shutdown server.runner
        pure ()
      catch _ => pure ()

private def scenarioOpenAIFiniteRecords (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let body ← bodyFixture ctx "openai_success_chat.json"
  let successBody ← bodyFixture ctx "responses/openai_success.json"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let observer : Delivery.ExchangeObserver :=
    fun record => records.modify fun current => current.push record
  let globalBefore ← ctx.records.get
  withRouteServer ctx (← makeConfigWith ctx {
      maxInFlight := 2
      exchangeDeadlineMs := 5000
      onExchange := some observer }) fun _server port => do
    setScenario ctx "openai-success"
    let before ← snapshotProviders ctx
    let beforeRecords ← records.get
    let response ← exchangeParsedAtPort ctx "openai-finite-records.success" port
      (rawOpenAIRequestAtPort ctx port body) 3000
    assertSuccess ctx "openai-finite-records.success" response successBody
    expectOpenAIProviderSecretAbsent ctx "openai-finite-records.success" response.body
    expectDispatchedOpenAI ctx "openai-finite-records.success" before
    checkUpstreamRequest ctx "openai-finite-records.success"
      (before.upstreamRequests + 1) body (expectedPath := "/v1/chat/completions")
      (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
    let firstId? ← match ← expectLocalRecordDelta ctx "openai-finite-records.success"
        records beforeRecords.size with
      | some record =>
          expect ctx "openai-finite-records.success.record_provider"
            (record.observation.provider == Llm.Deployment.ProviderId.openAI)
          expect ctx "openai-finite-records.success.record_model"
            (record.observation.observedModel == some "gpt-synthetic-gateway")
          expect ctx "openai-finite-records.success.record_outcome_success"
            (record.observation.outcome == .success)
          expect ctx "openai-finite-records.success.upstream_completed"
            record.upstreamCompleted
          expect ctx "openai-finite-records.success.delivery_response_unconfirmed"
            (record.delivery == .responseUnconfirmed)
          expectRecordPayloadFree ctx "openai-finite-records.success" record
          pure (some record.exchangeId)
      | none => pure none
    setScenario ctx "openai-status-400"
    let errorBefore ← snapshotProviders ctx
    let errorRecords ← records.get
    let errorResponse ← exchangeParsedAtPort ctx "openai-finite-records.provider-error" port
      (rawOpenAIRequestAtPort ctx port body) 3000
    assertError ctx "openai-finite-records.provider-error" errorResponse 400
      "synthetic_openai_code" "invalid_request_error" none
    expectOpenAIProviderSecretAbsent ctx "openai-finite-records.provider-error"
      errorResponse.body
    expectDispatchedOpenAI ctx "openai-finite-records.provider-error" errorBefore
    checkUpstreamRequest ctx "openai-finite-records.provider-error"
      (errorBefore.upstreamRequests + 1) body (expectedPath := "/v1/chat/completions")
      (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
    match ← expectLocalRecordDelta ctx "openai-finite-records.provider-error"
        records errorRecords.size with
    | some record =>
        expect ctx "openai-finite-records.provider-error.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-finite-records.provider-error.record_outcome"
          (record.observation.outcome == .providerError (some 400) none)
        expect ctx "openai-finite-records.provider-error.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-finite-records.provider-error.delivery"
          (record.delivery == .responseUnconfirmed)
        expectRecordPayloadFree ctx "openai-finite-records.provider-error" record
        match firstId? with
        | some firstId =>
            expect ctx "openai-finite-records.provider-error.distinct_id"
              (record.exchangeId != firstId)
        | none => pure ()
    | none => pure ()
    let headers := defaultHeadersAtPort port body
    setScenario ctx "openai-success"
    let refusalBeforeAuth ← snapshotProviders ctx
    let refusalRecordsAuth ← records.get
    let missingAuthRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
      (removeHeader headers "Authorization") body
    let authResponse ← exchangeParsedAtPort ctx "openai-finite-records.no-record-auth"
      port missingAuthRequest 3000
    assertError ctx "openai-finite-records.no-record-auth" authResponse 401
      "unauthorized" "authentication_error" none
    expectNoProviderProviders ctx "openai-finite-records.no-record-auth" refusalBeforeAuth
    expectNat ctx "openai-finite-records.no-record-auth.record_delta" 0
      ((← records.get).size - refusalRecordsAuth.size)
    let invalidBody ← bodyFixture ctx "invalid_json.json"
    let invalidHeaders := defaultHeadersAtPort port invalidBody
    let invalidRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
      invalidHeaders invalidBody
    let refusalBeforeAdmission ← snapshotProviders ctx
    let refusalRecordsAdmission ← records.get
    let admissionResponse ← exchangeParsedAtPort ctx "openai-finite-records.no-record-admission"
      port invalidRequest 3000
    assertError ctx "openai-finite-records.no-record-admission" admissionResponse 400
      "invalid_json" "invalid_request_error" none
    expectNoProviderProviders ctx "openai-finite-records.no-record-admission"
      refusalBeforeAdmission
    expectNat ctx "openai-finite-records.no-record-admission.record_delta" 0
      ((← records.get).size - refusalRecordsAdmission.size)
    let unknownBody :=
      "{\"model\":\"gpt-synthetic-unknown\",\"messages\":[{\"role\":\"user\",\"content\":\"unknown\"}]}".toUTF8
    let unknownRequest := buildRequest "POST" openAIChatCompletionsPath "HTTP/1.1"
      (defaultHeadersAtPort port unknownBody) unknownBody
    let refusalBeforeDeployment ← snapshotProviders ctx
    let refusalRecordsDeployment ← records.get
    let deploymentResponse ← exchangeParsedAtPort
      ctx "openai-finite-records.no-record-deployment" port unknownRequest 3000
    assertError ctx "openai-finite-records.no-record-deployment" deploymentResponse 404
      "deployment_not_found" "invalid_request_error" none
    expectNoProviderProviders ctx "openai-finite-records.no-record-deployment"
      refusalBeforeDeployment
    expectNat ctx "openai-finite-records.no-record-deployment.record_delta" 0
      ((← records.get).size - refusalRecordsDeployment.size)
    for mode in ["missing", "refused", "throw"] do
      ctx.openAIStoreMode.set mode
      setScenario ctx "openai-success"
      let label := "openai-finite-records.no-record-credential-" ++ mode
      let credBefore ← snapshotProviders ctx
      let credRecords ← records.get
      let credResponse ← exchangeParsedAtPort ctx label port
        (rawOpenAIRequestAtPort ctx port body) 3000
      assertError ctx label credResponse 500 "provider_credential_failed"
        "server_error" none
      expectNat ctx (label ++ ".deepseek_lookup_count") credBefore.deepSeekLookups
        (← ctx.lookups.get)
      expectNat ctx (label ++ ".openai_lookup_count")
        (credBefore.openAILookups + 1) (← ctx.openAILookups.get)
      expectNat ctx (label ++ ".upstream_request_count")
        credBefore.upstreamRequests (← stubRequestCount ctx)
      expectNat ctx (label ++ ".record_delta") 0
        ((← records.get).size - credRecords.size)
    ctx.openAIStoreMode.set "ok"
  expectNat ctx "openai-finite-records.default_observer_untouched" 0
    ((← ctx.records.get).size - globalBefore.size)
  let timeoutRecords ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let timeoutObserver : Delivery.ExchangeObserver :=
    fun record => timeoutRecords.modify fun current => current.push record
  withRouteServer ctx (← makeConfigWith ctx {
      maxInFlight := 1
      exchangeDeadlineMs := 150
      onExchange := some timeoutObserver }) fun _server port => do
    setScenario ctx "openai-deadline"
    let before ← snapshotProviders ctx
    let beforeRecords ← timeoutRecords.get
    let response ← exchangeParsedAtPort ctx "openai-finite-records.timeout" port
      (rawOpenAIRequestAtPort ctx port body) 3000
    assertError ctx "openai-finite-records.timeout" response 504
      "upstream_deadline_exceeded" "server_error" none
    expectOpenAIProviderSecretAbsent ctx "openai-finite-records.timeout" response.body
    expectDispatchedOpenAI ctx "openai-finite-records.timeout" before
    match ← expectLocalRecordDelta ctx "openai-finite-records.timeout"
        timeoutRecords beforeRecords.size with
    | some record =>
        expect ctx "openai-finite-records.timeout.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-finite-records.timeout.record_outcome"
          (record.observation.outcome == .deadline)
        expect ctx "openai-finite-records.timeout.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-finite-records.timeout.delivery"
          (record.delivery == .responseUnconfirmed)
        expectRecordPayloadFree ctx "openai-finite-records.timeout" record
    | none => pure ()

private def scenarioOpenAIStreamRecords (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let streamBody ← bodyFixture ctx "openai_stream_chat.json"
  let successFixture ← bodyFixture ctx "responses/openai_stream_success.sse"
  let noCompletionFixture ← bodyFixture ctx "responses/openai_stream_no_completion.sse"
  let limitFixture ← bodyFixture ctx "responses/openai_stream_limit_pending.sse"
  let validPrefix := limitFixture.extract 0 (limitFixture.size - 1)
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let observer : Delivery.ExchangeObserver :=
    fun record => records.modify fun current => current.push record
  let globalBefore ← ctx.records.get
  withRouteServer ctx (← makeConfigWith ctx {
      maxInFlight := 1
      exchangeDeadlineMs := 5000
      onExchange := some observer }) fun _server port => do
    setScenario ctx "openai-stream-success"
    let successBefore ← snapshotProviders ctx
    let successRecords ← records.get
    let successResponse ← sendStreamRawAtPort ctx port
      (rawOpenAIRequestAtPort ctx port streamBody)
    assertOpenAIStreamSuccess ctx "openai-stream-records.success" successResponse
      successFixture (expectedRequestId? := some "synthetic-openai-request-id-stream")
    expectDispatchedOpenAI ctx "openai-stream-records.success" successBefore
    checkOpenAIStreamUpstreamRequest ctx "openai-stream-records.success"
      (successBefore.upstreamRequests + 1) streamBody
    let firstId? ← match ← expectLocalRecordDelta ctx "openai-stream-records.success"
        records successRecords.size with
      | some record =>
          expect ctx "openai-stream-records.success.record_provider"
            (record.observation.provider == Llm.Deployment.ProviderId.openAI)
          expect ctx "openai-stream-records.success.record_model"
            (record.observation.observedModel == some "gpt-synthetic-gateway")
          expect ctx "openai-stream-records.success.record_outcome_success"
            (record.observation.outcome == .success)
          expect ctx "openai-stream-records.success.upstream_completed"
            record.upstreamCompleted
          expect ctx "openai-stream-records.success.delivery_delivered"
            (record.delivery == .delivered)
          expectRecordPayloadFree ctx "openai-stream-records.success" record
          pure (some record.exchangeId)
      | none => pure none
    setScenario ctx "openai-stream-no-completion"
    let eofBefore ← snapshotProviders ctx
    let eofRecords ← records.get
    let eofResponse ← sendStreamRawAtPort ctx port
      (rawOpenAIRequestAtPort ctx port streamBody)
    expect ctx "openai-stream-records.eof.head_present" eofResponse.headPresent
    expectNat ctx "openai-stream-records.eof.status" 200 eofResponse.status
    expect ctx "openai-stream-records.eof.chunked"
      (containsSubstr eofResponse.transferEncoding "chunked")
    expect ctx "openai-stream-records.eof.decoded_bytes" (eofResponse.decoded == noCompletionFixture)
    expect ctx "openai-stream-records.eof.no_terminal_chunk" (!eofResponse.terminalChunk)
    expect ctx "openai-stream-records.eof.incomplete" (!eofResponse.complete)
    expectDispatchedOpenAI ctx "openai-stream-records.eof" eofBefore
    checkOpenAIStreamUpstreamRequest ctx "openai-stream-records.eof"
      (eofBefore.upstreamRequests + 1) streamBody
    match ← expectLocalRecordDelta ctx "openai-stream-records.eof" records
        eofRecords.size with
    | some record =>
        expect ctx "openai-stream-records.eof.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-stream-records.eof.record_outcome_truncated"
          (record.observation.outcome == .truncated)
        expect ctx "openai-stream-records.eof.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-stream-records.eof.delivery_failed"
          (record.delivery == .failed)
        expectRecordPayloadFree ctx "openai-stream-records.eof" record
    | none => pure ()
    setScenario ctx "openai-status-400"
    let precommitBefore ← snapshotProviders ctx
    let precommitRecords ← records.get
    let precommitResponse ← exchangeParsedAtPort ctx "openai-stream-records.precommit"
      port (rawOpenAIRequestAtPort ctx port streamBody) 3000
    assertOpenAIStreamError ctx "openai-stream-records.precommit" precommitResponse 400
      "synthetic_openai_code" "invalid_request_error" none
    expectDispatchedOpenAI ctx "openai-stream-records.precommit" precommitBefore
    checkOpenAIStreamUpstreamRequest ctx "openai-stream-records.precommit"
      (precommitBefore.upstreamRequests + 1) streamBody
    match ← expectLocalRecordDelta ctx "openai-stream-records.precommit" records
        precommitRecords.size with
    | some record =>
        expect ctx "openai-stream-records.precommit.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-stream-records.precommit.record_outcome"
          (record.observation.outcome == .providerError (some 400) none)
        expect ctx "openai-stream-records.precommit.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-stream-records.precommit.delivery_pre_commit_error"
          (record.delivery == .preCommitError)
        expectRecordPayloadFree ctx "openai-stream-records.precommit" record
        match firstId? with
        | some firstId =>
            expect ctx "openai-stream-records.precommit.distinct_id"
              (record.exchangeId != firstId)
        | none => pure ()
    | none => pure ()
  withRouteServer ctx (← makeConfigWith ctx {
      maxInFlight := 1
      exchangeDeadlineMs := 5000
      streamLimits := { maxPendingEventBytes := 64, maxResponseBytes := some 1024 }
      onExchange := some observer }) fun _server port => do
    setScenario ctx "openai-stream-limit-single"
    let limitBefore ← snapshotProviders ctx
    let limitRecords ← records.get
    let limitResponse ← sendStreamRawAtPort ctx port
      (rawOpenAIRequestAtPort ctx port streamBody)
    expect ctx "openai-stream-records.limit.head_present" limitResponse.headPresent
    expectNat ctx "openai-stream-records.limit.status" 200 limitResponse.status
    expect ctx "openai-stream-records.limit.chunked"
      (containsSubstr limitResponse.transferEncoding "chunked")
    expect ctx "openai-stream-records.limit.prefix_only"
      (limitResponse.decoded == validPrefix)
    expect ctx "openai-stream-records.limit.no_terminal_chunk"
      (!limitResponse.terminalChunk)
    expect ctx "openai-stream-records.limit.incomplete" (!limitResponse.complete)
    expectOpenAIProviderSecretAbsent ctx "openai-stream-records.limit"
      limitResponse.decoded
    expectDispatchedOpenAI ctx "openai-stream-records.limit" limitBefore
    checkOpenAIStreamUpstreamRequest ctx "openai-stream-records.limit"
      (limitBefore.upstreamRequests + 1) streamBody
    match ← expectLocalRecordDelta ctx "openai-stream-records.limit" records
        limitRecords.size with
    | some record =>
        let breach := Llm.Limits.LimitBreach.pendingEventBytes 65 64
        expect ctx "openai-stream-records.limit.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-stream-records.limit.record_model"
          (record.observation.observedModel == none)
        expect ctx "openai-stream-records.limit.observation_limit_breach"
          (record.observation.outcome == .limitBreach breach)
        expect ctx "openai-stream-records.limit.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-stream-records.limit.delivery_limit_breach"
          (record.delivery == Delivery.DeliveryOutcome.limitBreach breach)
        expectRecordPayloadFree ctx "openai-stream-records.limit" record
    | none => pure ()
  expectNat ctx "openai-stream-records.default_observer_untouched" 0
    ((← ctx.records.get).size - globalBefore.size)

private def scenarioOpenAIResponsesRoute (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let body ← bodyFixture ctx "openai_responses_finite.json"
  let headers := defaultHeaders ctx body
  let methodRequest := buildRequest "GET" openAIResponsesPath "HTTP/1.1" headers body
  expectOpenAIResponsesRefusal ctx "openai-responses-route.method" "openai-responses-success"
    methodRequest 405 "method_not_allowed" "invalid_request_error" none
  let versionRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.0" headers body
  expectOpenAIResponsesRefusal ctx "openai-responses-route.version"
    "openai-responses-success" versionRequest 400 "invalid_request" "invalid_request_error"
    (some "version")
  let queryRequest := buildRequest "POST"
    "/openai/v1/responses?api-version=1" "HTTP/1.1" headers body
  expectOpenAIResponsesRefusal ctx "openai-responses-route.target.query"
    "openai-responses-success" queryRequest 404 "route_not_found" "invalid_request_error"
    none
  let trailingRequest := buildRequest "POST"
    "/openai/v1/responses/" "HTTP/1.1" headers body
  expectOpenAIResponsesRefusal ctx "openai-responses-route.target.trailing"
    "openai-responses-success" trailingRequest 404 "route_not_found"
    "invalid_request_error" none
  let otherRequest := buildRequest "POST" "/openai/v1/other" "HTTP/1.1" headers body
  expectOpenAIResponsesRefusal ctx "openai-responses-route.target.other_path"
    "openai-responses-success" otherRequest 404 "route_not_found"
    "invalid_request_error" none
  let bareRequest := buildRequest "POST" "/v1/responses" "HTTP/1.1" headers body
  expectOpenAIResponsesRefusal ctx "openai-responses-route.target.bare_path"
    "openai-responses-success" bareRequest 404 "route_not_found"
    "invalid_request_error" none
  let anthropicRequest := buildRequest "POST" "/anthropic/v1/messages" "HTTP/1.1"
    headers body
  expectOpenAIResponsesRefusal ctx "openai-responses-route.target.anthropic"
    "openai-responses-success" anthropicRequest 404 "route_not_found"
    "invalid_request_error" none
  let azureRequest := buildRequest "POST"
    "/azure/openai/deployments/synthetic/chat/completions" "HTTP/1.1" headers body
  expectOpenAIResponsesRefusal ctx "openai-responses-route.target.azure"
    "openai-responses-success" azureRequest 404 "route_not_found"
    "invalid_request_error" none
  let completionsRequest := buildRequest "POST" "/openai/v1/completions" "HTTP/1.1"
    headers body
  expectOpenAIResponsesRefusal ctx "openai-responses-route.target.completions"
    "openai-responses-success" completionsRequest 404 "route_not_found"
    "invalid_request_error" none
  let embeddingsRequest := buildRequest "POST" "/openai/v1/embeddings" "HTTP/1.1"
    headers body
  expectOpenAIResponsesRefusal ctx "openai-responses-route.target.embeddings"
    "openai-responses-success" embeddingsRequest 404 "route_not_found"
    "invalid_request_error" none
  let unknownHeaderRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (headers ++ [("X-Forwarded-For", "127.0.0.1")]) body
  expectOpenAIResponsesRefusal ctx "openai-responses-route.headers.unknown"
    "openai-responses-success" unknownHeaderRequest 400 "unsupported_header"
    "invalid_request_error" (some "x-forwarded-for")
  let duplicateTypeRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (headers ++ [("Content-Type", "application/json")]) body
  expectOpenAIResponsesRefusal ctx "openai-responses-route.headers.duplicate_content_type"
    "openai-responses-success" duplicateTypeRequest 400 "unsupported_header"
    "invalid_request_error" (some "content-type")
  let missingTypeRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (removeHeader headers "Content-Type") body
  expectOpenAIResponsesRefusal ctx "openai-responses-route.headers.missing_content_type"
    "openai-responses-success" missingTypeRequest 415 "unsupported_media_type"
    "invalid_request_error" none
  let wrongTypeRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (replaceHeader headers "Content-Type" "text/plain") body
  expectOpenAIResponsesRefusal ctx "openai-responses-route.headers.wrong_content_type"
    "openai-responses-success" wrongTypeRequest 415 "unsupported_media_type"
    "invalid_request_error" none
  setScenario ctx "openai-responses-success"
  let successBody ← bodyFixture ctx "responses/openai_responses_finite.json"
  let charsetHeaders := replaceHeader headers "Content-Type"
    "application/json; charset=utf-8"
  let before ← snapshotProviders ctx
  let response ← sendOpenAIResponsesRequest ctx openAIResponsesPath body charsetHeaders
  assertSuccess ctx "openai-responses-route.charset" response successBody
  expectOpenAIProviderSecretAbsent ctx "openai-responses-route.charset" response.body
  expectDispatchedOpenAI ctx "openai-responses-route.charset" before
  checkUpstreamRequest ctx "openai-responses-route.charset"
    (before.upstreamRequests + 1) body
    (expectedPath := "/v1/responses")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)

private def scenarioOpenAIResponsesAuth (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let body ← bodyFixture ctx "openai_responses_finite.json"
  let base := defaultHeaders ctx body
  let missingRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (removeHeader base "Authorization") body
  expectOpenAIResponsesRefusal ctx "openai-responses-auth.missing"
    "openai-responses-success" missingRequest 401 "unauthorized"
    "authentication_error" none
  let malformedBody ← bodyFixture ctx "invalid_json.json"
  let malformedHeaders := defaultHeaders ctx malformedBody
  let missingInvalidBodyRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (removeHeader malformedHeaders "Authorization") malformedBody
  expectOpenAIResponsesRefusal ctx "openai-responses-auth.missing_before_body"
    "openai-responses-success" missingInvalidBodyRequest 401 "unauthorized"
    "authentication_error" none
  let duplicateRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (base ++ [("Authorization", "Bearer wrong-synthetic-token")]) body
  expectOpenAIResponsesRefusal ctx "openai-responses-auth.duplicate"
    "openai-responses-success" duplicateRequest 401 "unauthorized"
    "authentication_error" none
  let malformedRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (replaceHeader base "Authorization" "Basic synthetic") body
  expectOpenAIResponsesRefusal ctx "openai-responses-auth.malformed"
    "openai-responses-success" malformedRequest 401 "unauthorized"
    "authentication_error" none
  let wrongRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (replaceHeader base "Authorization" "Bearer wrong-synthetic-token") body
  expectOpenAIResponsesRefusal ctx "openai-responses-auth.wrong"
    "openai-responses-success" wrongRequest 401 "unauthorized"
    "authentication_error" none
  setScenario ctx "openai-responses-success"
  let successBody ← bodyFixture ctx "responses/openai_responses_finite.json"
  let before ← snapshotProviders ctx
  let response ← sendOpenAIResponsesValid ctx body
  assertSuccess ctx "openai-responses-auth.accepted" response successBody
  expectOpenAIProviderSecretAbsent ctx "openai-responses-auth.accepted" response.body
  expectDispatchedOpenAI ctx "openai-responses-auth.accepted" before
  checkUpstreamRequest ctx "openai-responses-auth.accepted"
    (before.upstreamRequests + 1) body
    (expectedPath := "/v1/responses")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)

private def scenarioOpenAIResponsesAdmission (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let check (label fixture : String) (status : Nat) (code : String)
      (param : Option String := none) : IO Unit := do
    let body ← bodyFixture ctx fixture
    let request := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
      (defaultHeaders ctx body) body
    expectOpenAIResponsesRefusal ctx label "openai-responses-success" request status code
      "invalid_request_error" param
  check "openai-responses-admission.invalid_json" "invalid_json.json" 400 "invalid_json"
  check "openai-responses-admission.non_object" "non_object_root.json" 400 "invalid_body"
  check "openai-responses-admission.duplicate_key" "duplicate_nested_key.json" 400
    "duplicate_json_key"
  check "openai-responses-admission.escaped_duplicate" "escaped_duplicate_key.json" 400
    "duplicate_json_key"
  check "openai-responses-admission.routing_override"
    "openai_responses_routing_override.json" 400 "routing_override_forbidden"
    (some "base_url")
  check "openai-responses-admission.privileged_mode"
    "openai_responses_privileged_mode.json" 400 "unsupported_mode" (some "store")
  check "openai-responses-admission.invalid_input"
    "openai_responses_invalid_input.json" 400 "invalid_parameter" (some "input")
  let emptyRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (defaultHeaders ctx ByteArray.empty) ByteArray.empty
  expectOpenAIResponsesRefusal ctx "openai-responses-admission.empty_body"
    "openai-responses-success" emptyRequest 400 "empty_body" "invalid_request_error" none
  setScenario ctx "openai-responses-success"
  let limitExactBody := openAIResponsesLimitBody maxBodyBytes
  let successBody ← bodyFixture ctx "responses/openai_responses_finite.json"
  let beforeExact ← snapshotProviders ctx
  let exactResponse ← sendOpenAIResponsesValid ctx limitExactBody
  assertSuccess ctx "openai-responses-admission.body_limit_exact" exactResponse successBody
  expectOpenAIProviderSecretAbsent ctx "openai-responses-admission.body_limit_exact"
    exactResponse.body
  expectDispatchedOpenAI ctx "openai-responses-admission.body_limit_exact" beforeExact
  checkUpstreamRequest ctx "openai-responses-admission.body_limit_exact"
    (beforeExact.upstreamRequests + 1) limitExactBody
    (expectedPath := "/v1/responses")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
  let tooLargeBody := openAIResponsesLimitBody (maxBodyBytes + 1)
  let tooLargeRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (defaultHeaders ctx tooLargeBody) tooLargeBody
  setScenario ctx "openai-responses-success"
  let tooLargeBefore ← snapshotProviders ctx
  let tooLargeResponse ← sendRaw ctx tooLargeRequest
  expectNat ctx "openai-responses-admission.body_limit_too_large.status" 413
    tooLargeResponse.status
  expectNoProviderProviders ctx "openai-responses-admission.body_limit_too_large"
    tooLargeBefore
  let streamedHeaders := removeHeader (defaultHeaders ctx ByteArray.empty) "Content-Length"
  let streamedHeaders := replaceHeader streamedHeaders "Transfer-Encoding" "chunked"
  let streamedHeadLines := ("POST " ++ openAIResponsesPath ++ " HTTP/1.1") ::
    (streamedHeaders.map fun (n, v) => n ++ ": " ++ v)
  let streamedRequest := (String.intercalate "\r\n" streamedHeadLines ++ "\r\n\r\n").toUTF8
    ++ chunkedBody tooLargeBody
  setScenario ctx "openai-responses-success"
  let streamedBefore ← snapshotProviders ctx
  let streamedResponse ← sendRaw ctx streamedRequest
  expect ctx "openai-responses-admission.body_limit_streamed.closed_without_status"
    (streamedResponse.status == 0)
  expectNoProviderProviders ctx "openai-responses-admission.body_limit_streamed"
    streamedBefore
  let payload ← bodyFixture ctx "openai_responses_finite.json"
  let trailerHeaders := removeHeader (defaultHeaders ctx payload) "Content-Length"
  let trailerHeaders := replaceHeader trailerHeaders "Transfer-Encoding" "chunked"
  let trailerHeadLines := ("POST " ++ openAIResponsesPath ++ " HTTP/1.1") ::
    (trailerHeaders.map fun (n, v) => n ++ ": " ++ v)
  let trailerBody := (natToHex payload.size ++ "\r\n").toUTF8 ++ payload ++ "\r\n".toUTF8
    ++ "0\r\nX-Synthetic-Trailer: inert\r\n\r\n".toUTF8
  let trailerRequest := (String.intercalate "\r\n" trailerHeadLines ++ "\r\n\r\n").toUTF8
    ++ trailerBody
  expectOpenAIResponsesRefusal ctx "openai-responses-admission.body_trailers"
    "openai-responses-success" trailerRequest 400 "invalid_request"
    "invalid_request_error" (some "trailer")

private def scenarioOpenAIResponsesDeployment (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  setScenario ctx "openai-responses-success"
  let body ← bodyFixture ctx "openai_responses_finite.json"
  let successBody ← bodyFixture ctx "responses/openai_responses_finite.json"
  let before ← snapshotProviders ctx
  let response ← sendOpenAIResponsesValid ctx body
  assertSuccess ctx "openai-responses-deployment.accepted" response successBody
  expectOpenAIProviderSecretAbsent ctx "openai-responses-deployment.accepted" response.body
  expectDispatchedOpenAI ctx "openai-responses-deployment.accepted" before
  checkUpstreamRequest ctx "openai-responses-deployment.accepted"
    (before.upstreamRequests + 1) body
    (expectedPath := "/v1/responses")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
  let unknownBody ← bodyFixture ctx "openai_responses_unknown.json"
  let unknownRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (defaultHeaders ctx unknownBody) unknownBody
  expectOpenAIResponsesRefusal ctx "openai-responses-deployment.unknown"
    "openai-responses-success" unknownRequest 404 "deployment_not_found"
    "invalid_request_error" none
  let rewriteBody ← bodyFixture ctx "openai_responses_rewrite.json"
  let rewriteRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (defaultHeaders ctx rewriteBody) rewriteBody
  expectOpenAIResponsesRefusal ctx "openai-responses-deployment.rewrite"
    "openai-responses-success" rewriteRequest 400 "model_rewrite_unsupported"
    "invalid_request_error" none
  let chatOnlyBody :=
    "{\"model\":\"gpt-synthetic-gateway\",\"stream\":false,\"input\":\"chat-only deployment probe\"}".toUTF8
  let chatOnlyRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (defaultHeaders ctx chatOnlyBody) chatOnlyBody
  expectOpenAIResponsesRefusal ctx "openai-responses-deployment.chat_only_model"
    "openai-responses-success" chatOnlyRequest 404 "deployment_not_found"
    "invalid_request_error" none

private def scenarioOpenAIResponsesCredential (ctx : CheckState) : IO Unit := do
  expectOpenAIResponsesProviderCredentialFailure ctx "openai-responses-credential.missing"
    "missing"
  expectOpenAIResponsesProviderCredentialFailure ctx "openai-responses-credential.refused"
    "refused"
  expectOpenAIResponsesProviderCredentialFailure ctx "openai-responses-credential.throws"
    "throw"
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  setScenario ctx "openai-responses-success"
  let body ← bodyFixture ctx "openai_responses_finite.json"
  let base := defaultHeaders ctx body
  let before ← snapshotProviders ctx
  let missingRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (removeHeader base "Authorization") body
  let response1 ← sendRaw ctx missingRequest
  assertError ctx "openai-responses-credential.ordering.missing_auth" response1 401
    "unauthorized" "authentication_error" none
  let invalidBody ← bodyFixture ctx "invalid_json.json"
  let response2 ← sendRaw ctx (buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (defaultHeaders ctx invalidBody) invalidBody)
  assertError ctx "openai-responses-credential.ordering.invalid_json" response2 400
    "invalid_json" "invalid_request_error" none
  let unknownBody ← bodyFixture ctx "openai_responses_unknown.json"
  let response3 ← sendRaw ctx (buildRequest "POST" openAIResponsesPath "HTTP/1.1"
    (defaultHeaders ctx unknownBody) unknownBody)
  assertError ctx "openai-responses-credential.ordering.unknown_deployment" response3 404
    "deployment_not_found" "invalid_request_error" none
  expectNoProviderProviders ctx "openai-responses-credential.ordering" before
  setScenario ctx "openai-responses-success"
  let successBody ← bodyFixture ctx "responses/openai_responses_finite.json"
  let acceptedBefore ← snapshotProviders ctx
  let accepted ← sendOpenAIResponsesValid ctx body
  assertSuccess ctx "openai-responses-credential.accepted" accepted successBody
  expectOpenAIProviderSecretAbsent ctx "openai-responses-credential.accepted" accepted.body
  expectDispatchedOpenAI ctx "openai-responses-credential.accepted" acceptedBefore
  checkUpstreamRequest ctx "openai-responses-credential.accepted"
    (acceptedBefore.upstreamRequests + 1) body
    (expectedPath := "/v1/responses")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
  ctx.openAIStoreMode.set "ok"

private def scenarioOpenAIResponsesFiniteSuccess (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let body ← bodyFixture ctx "openai_responses_finite.json"
  let rows : List (String × String × String) := [
    ("openai-responses-finite-success", "openai-responses-success",
      "responses/openai_responses_finite.json"),
    ("openai-responses-finite-success.no-usage", "openai-responses-no-usage",
      "responses/openai_responses_finite_no_usage.json"),
    ("openai-responses-finite-success.tool-call", "openai-responses-tool-call",
      "responses/openai_responses_finite_tool_call.json")]
  for (label, scenario, relative) in rows do
    setScenario ctx scenario
    let expectedBody ← bodyFixture ctx relative
    let before ← snapshotProviders ctx
    let response ← sendOpenAIResponsesValid ctx body
    assertSuccess ctx label response expectedBody
    expectOpenAIProviderSecretAbsent ctx label response.body
    expectDispatchedOpenAI ctx label before
    checkUpstreamRequest ctx label (before.upstreamRequests + 1) body
      (expectedPath := "/v1/responses")
      (expectedAuthorization := "Bearer " ++ openAIProviderSecret)

private def scenarioOpenAIResponsesUpstreamErrorWithHeaders (ctx : CheckState)
    (label scenario : String) (expectedStatus : Nat) (expectedCode expectedType : String)
    (expectedRequestId? expectedRetry? : Option String) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  setScenario ctx scenario
  let body ← bodyFixture ctx "openai_responses_finite.json"
  let before ← snapshotProviders ctx
  let response ← sendOpenAIResponsesValid ctx body
  assertError ctx label response expectedStatus expectedCode expectedType none
  expectOpenAIProviderSecretAbsent ctx label response.body
  expectDispatchedOpenAI ctx label before
  checkUpstreamRequest ctx label (before.upstreamRequests + 1) body
    (expectedPath := "/v1/responses")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
  match expectedRequestId? with
  | some value => expectHeader ctx label response "X-Request-Id" value
  | none => expectHeaderAbsent ctx label response "X-Request-Id"
  match expectedRetry? with
  | some value => expectHeader ctx label response "Retry-After" value
  | none => expectHeaderAbsent ctx label response "Retry-After"
  let responseText := (String.fromUTF8? response.body).getD ""
  let providerErrorText ← readFixtureText ctx "responses/openai_responses_provider_error.json"
  expect ctx (label ++ ".provider_marker_detector_control")
    (containsSubstr providerErrorText "provider-secret-marker")
  expect ctx (label ++ ".provider_marker_absent")
    (!containsSubstr responseText "provider-secret-marker")
  expect ctx (label ++ ".provider_url_absent")
    (!containsSubstr responseText "provider.invalid")
  expect ctx (label ++ ".provider_account_absent")
    (!containsSubstr responseText "account-9876")

private def scenarioOpenAIResponsesUpstreamError (ctx : CheckState) (label scenario : String)
    (expectedStatus : Nat) (expectedCode expectedType : String) : IO Unit :=
  scenarioOpenAIResponsesUpstreamErrorWithHeaders ctx label scenario expectedStatus
    expectedCode expectedType none none

private def scenarioOpenAIResponsesUpstreamMalformed (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  setScenario ctx "openai-responses-malformed"
  let body ← bodyFixture ctx "openai_responses_finite.json"
  let before ← snapshotProviders ctx
  let response ← sendOpenAIResponsesValid ctx body
  assertError ctx "openai-responses-upstream-malformed" response 502 "upstream_failed"
    "server_error" none
  expectOpenAIProviderSecretAbsent ctx "openai-responses-upstream-malformed" response.body
  expectDispatchedOpenAI ctx "openai-responses-upstream-malformed" before
  checkUpstreamRequest ctx "openai-responses-upstream-malformed"
    (before.upstreamRequests + 1) body
    (expectedPath := "/v1/responses")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
  let responseText := (String.fromUTF8? response.body).getD ""
  let malformedText ← readFixtureText ctx "responses/openai_responses_malformed.json"
  expect ctx "openai-responses-upstream-malformed.marker_detector_control"
    (containsSubstr malformedText "not-valid-json-responses-marker")
  expect ctx "openai-responses-upstream-malformed.marker_absent"
    (!containsSubstr responseText "not-valid-json-responses-marker")
  expectHeaderAbsent ctx "openai-responses-upstream-malformed" response "Retry-After"
  expectHeaderAbsent ctx "openai-responses-upstream-malformed" response "X-Request-Id"

private def scenarioOpenAIResponsesStreamParity (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  setScenario ctx "openai-responses-stream-success"
  let body ← bodyFixture ctx "openai_responses_stream.json"
  let fixture ← bodyFixture ctx "responses/openai_responses_stream_success.sse"
  let fixtureText := (String.fromUTF8? fixture).getD ""
  let chatSuccessText ← readFixtureText ctx "responses/openai_stream_success.sse"
  expect ctx "openai-responses-stream-parity.named_completion_present"
    (containsSubstr fixtureText "event: response.completed")
  expect ctx "openai-responses-stream-parity.done_marker_absent"
    (!containsSubstr fixtureText "data: [DONE]")
  expect ctx "openai-responses-stream-parity.done_marker_detector_control"
    (containsSubstr chatSuccessText "data: [DONE]")
  let before ← snapshotProviders ctx
  let response ← sendStreamRaw ctx
    (buildRequest "POST" openAIResponsesPath "HTTP/1.1"
      (defaultHeaders ctx body) body)
  assertOpenAIResponsesStreamSuccess ctx "openai-responses-stream-parity" response fixture
    (expectedRequestId? := some "synthetic-responses-request-id-stream")
  expectDispatchedOpenAI ctx "openai-responses-stream-parity" before
  checkOpenAIResponsesStreamUpstreamRequest ctx "openai-responses-stream-parity"
    (before.upstreamRequests + 1) body
  let syntheticChunked :=
    ("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ++
      "Transfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n").toUTF8
  let chunkedControl := parseStreamResponse syntheticChunked
  expect ctx "openai-responses-stream-parity.terminal_chunk_detector_control"
    chunkedControl.terminalChunk
  expect ctx "openai-responses-stream-parity.chunked_body_detector_control"
    (chunkedControl.decoded == "hello".toUTF8)
  let headOnly :=
    ("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ++
      "Transfer-Encoding: chunked\r\n\r\n").toUTF8
  expect ctx "openai-responses-stream-parity.terminal_chunk_detector_negative_control"
    (!(parseStreamResponse headOnly).terminalChunk)

private def scenarioOpenAIResponsesStreamToolUsage (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  setScenario ctx "openai-responses-stream-tool-fragments"
  let body ← bodyFixture ctx "openai_responses_stream.json"
  let fixture ← bodyFixture ctx "responses/openai_responses_stream_tool_usage.sse"
  let before ← snapshotProviders ctx
  let beforeRecords ← ctx.records.get
  let response ← sendStreamRaw ctx
    (buildRequest "POST" openAIResponsesPath "HTTP/1.1"
      (defaultHeaders ctx body) body)
  assertOpenAIResponsesStreamSuccess ctx "openai-responses-stream-tool-usage" response
    fixture
  expectDispatchedOpenAI ctx "openai-responses-stream-tool-usage" before
  checkOpenAIResponsesStreamUpstreamRequest ctx "openai-responses-stream-tool-usage"
    (before.upstreamRequests + 1) body
  let observed ← waitForCondition
    (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 1000
  expect ctx "openai-responses-stream-tool-usage.record_observed" observed
  let after ← ctx.records.get
  expectNat ctx "openai-responses-stream-tool-usage.record_count_delta" 1
    (after.size - beforeRecords.size)
  if after.size > beforeRecords.size then
    match after.toList.reverse with
    | record :: _ =>
        expect ctx "openai-responses-stream-tool-usage.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-stream-tool-usage.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-stream-tool-usage.record_requested_model"
          (record.observation.requestedModel == "gpt-synthetic-responses")
        expect ctx "openai-responses-stream-tool-usage.record_model"
          (record.observation.observedModel == some "gpt-synthetic-responses")
        expect ctx "openai-responses-stream-tool-usage.record_success"
          (record.observation.outcome == .success)
        expect ctx "openai-responses-stream-tool-usage.record_upstream_completed"
          record.upstreamCompleted
        expect ctx "openai-responses-stream-tool-usage.record_delivery_delivered"
          (record.delivery == .delivered)
        expectNat ctx "openai-responses-stream-tool-usage.sse_events" 4
          record.observation.sseEvents
        expect ctx "openai-responses-stream-tool-usage.usage_complete"
          (record.observation.usage.availability == .complete)
        expect ctx "openai-responses-stream-tool-usage.usage_input_known"
          (record.observation.usage.input == .known 14)
        expect ctx "openai-responses-stream-tool-usage.usage_output_known"
          (record.observation.usage.output == .known 8)
        expect ctx "openai-responses-stream-tool-usage.usage_total_known"
          (record.observation.usage.totalReported == .known 22)
        expect ctx "openai-responses-stream-tool-usage.usage_cache_missing"
          (record.observation.usage.cacheRead == .missing)
        expect ctx "openai-responses-stream-tool-usage.usage_reasoning_missing"
          (record.observation.usage.reasoning == .missing)
        expectRecordPayloadFreeResponses ctx "openai-responses-stream-tool-usage" record
    | [] => recordFailure ctx "openai-responses-stream-tool-usage.record_missing"
  else
    recordFailure ctx "openai-responses-stream-tool-usage.record_missing"

private def scenarioOpenAIResponsesStreamTerminal (ctx : CheckState)
    (label scenario relative : String) (expectedModel : Option String)
    (expectedOutcome : Llm.Lifecycle.AttemptOutcome)
    (expectedDelivery : Delivery.DeliveryOutcome)
    (expectedAvailability : Llm.Usage.UsageAvailability)
    (expectedInput expectedOutput expectedTotal : Llm.Usage.Count)
    (expectedSseEvents : Nat) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  setScenario ctx scenario
  let body ← bodyFixture ctx "openai_responses_stream.json"
  let fixture ← bodyFixture ctx relative
  let before ← snapshotProviders ctx
  let beforeRecords ← ctx.records.get
  let response ← sendStreamRaw ctx
    (buildRequest "POST" openAIResponsesPath "HTTP/1.1"
      (defaultHeaders ctx body) body)
  expect ctx (label ++ ".head_present") response.headPresent
  expectNat ctx (label ++ ".status") 200 response.status
  expect ctx (label ++ ".chunked")
    (containsSubstr response.transferEncoding "chunked")
  expect ctx (label ++ ".decoded_bytes_equal_stub_sent") (response.decoded == fixture)
  expect ctx (label ++ ".no_terminal_chunk") (!response.terminalChunk)
  expect ctx (label ++ ".incomplete") (!response.complete)
  expectOpenAIProviderSecretAbsent ctx label response.decoded
  expectDispatchedOpenAI ctx label before
  checkOpenAIResponsesStreamUpstreamRequest ctx label
    (before.upstreamRequests + 1) body
  let observed ← waitForCondition
    (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 1000
  expect ctx (label ++ ".record_observed") observed
  let after ← ctx.records.get
  expectNat ctx (label ++ ".record_count_delta") 1
    (after.size - beforeRecords.size)
  match after.toList.reverse with
  | record :: _ =>
      expect ctx (label ++ ".record_provider")
        (record.observation.provider == Llm.Deployment.ProviderId.openAI)
      expect ctx (label ++ ".record_operation")
        (record.observation.operation == .responses)
      expect ctx (label ++ ".record_requested_model")
        (record.observation.requestedModel == "gpt-synthetic-responses")
      expect ctx (label ++ ".record_model")
        (record.observation.observedModel == expectedModel)
      expect ctx (label ++ ".record_outcome")
        (record.observation.outcome == expectedOutcome)
      expect ctx (label ++ ".upstream_not_completed") (!record.upstreamCompleted)
      expect ctx (label ++ ".record_delivery")
        (record.delivery == expectedDelivery)
      expectNat ctx (label ++ ".observation_response_bytes") fixture.size
        record.observation.responseBytes
      expectNat ctx (label ++ ".sse_events") expectedSseEvents
        record.observation.sseEvents
      expect ctx (label ++ ".usage_availability")
        (record.observation.usage.availability == expectedAvailability)
      expect ctx (label ++ ".usage_input")
        (record.observation.usage.input == expectedInput)
      expect ctx (label ++ ".usage_output")
        (record.observation.usage.output == expectedOutput)
      expect ctx (label ++ ".usage_total")
        (record.observation.usage.totalReported == expectedTotal)
      expectRecordPayloadFreeResponses ctx label record
  | [] => recordFailure ctx (label ++ ".record_missing")

private def scenarioOpenAIResponsesStreamError (ctx : CheckState) : IO Unit := do
  let successText ← readFixtureText ctx "responses/openai_responses_stream_success.sse"
  let fixtureText ← readFixtureText ctx "responses/openai_responses_stream_error.sse"
  expect ctx "openai-responses-stream-error.named_error_present"
    (containsSubstr fixtureText "event: error")
  expect ctx "openai-responses-stream-error.completion_detector_control"
    (containsSubstr successText "event: response.completed")
  expect ctx "openai-responses-stream-error.completion_absent"
    (!containsSubstr fixtureText "event: response.completed")
  scenarioOpenAIResponsesStreamTerminal ctx "openai-responses-stream-error"
    "openai-responses-stream-error" "responses/openai_responses_stream_error.sse"
    (some "gpt-synthetic-responses")
    (.providerError none (some "synthetic_openai_responses_error")) .failed
    .unknown .missing .missing .missing 3

private def scenarioOpenAIResponsesStreamFailed (ctx : CheckState) : IO Unit := do
  let fixtureText ← readFixtureText ctx "responses/openai_responses_stream_failed.sse"
  expect ctx "openai-responses-stream-failed.named_failed_present"
    (containsSubstr fixtureText "event: response.failed")
  expect ctx "openai-responses-stream-failed.completion_detector_control"
    (containsSubstr fixtureText "event: response.failed")
  expect ctx "openai-responses-stream-failed.completion_absent"
    (!containsSubstr fixtureText "event: response.completed")
  scenarioOpenAIResponsesStreamTerminal ctx "openai-responses-stream-failed"
    "openai-responses-stream-failed" "responses/openai_responses_stream_failed.sse"
    (some "gpt-synthetic-responses")
    (.providerError none (some "synthetic_openai_responses_failed")) .failed
    .unknown .missing .missing .missing 3

private def scenarioOpenAIResponsesStreamIncomplete (ctx : CheckState) : IO Unit := do
  let fixtureText ← readFixtureText ctx "responses/openai_responses_stream_incomplete.sse"
  expect ctx "openai-responses-stream-incomplete.named_incomplete_present"
    (containsSubstr fixtureText "event: response.incomplete")
  expect ctx "openai-responses-stream-incomplete.completion_absent"
    (!containsSubstr fixtureText "event: response.completed")
  scenarioOpenAIResponsesStreamTerminal ctx "openai-responses-stream-incomplete"
    "openai-responses-stream-incomplete"
    "responses/openai_responses_stream_incomplete.sse"
    (some "gpt-synthetic-responses") .truncated .failed .partial (.known 5) (.known 2)
    (.known 7) 2

private def scenarioOpenAIResponsesStreamNoCompletion (ctx : CheckState) : IO Unit := do
  let successText ← readFixtureText ctx "responses/openai_responses_stream_success.sse"
  let fixtureText ← readFixtureText ctx "responses/openai_responses_stream_no_terminal.sse"
  expect ctx "openai-responses-stream-no-completion.completion_present_control"
    (containsSubstr successText "event: response.completed")
  expect ctx "openai-responses-stream-no-completion.completion_absent"
    (!containsSubstr fixtureText "event: response.completed")
  scenarioOpenAIResponsesStreamTerminal ctx "openai-responses-stream-no-completion"
    "openai-responses-stream-no-completion"
    "responses/openai_responses_stream_no_terminal.sse"
    (some "gpt-synthetic-responses") .truncated .failed .unknown .missing .missing
    .missing 2

private def scenarioOpenAIResponsesStreamPendingLimit (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let limit : Nat := 64
  let fixture ← bodyFixture ctx "responses/openai_responses_stream_limit_pending.sse"
  let validPrefix := fixture.extract 0 (fixture.size - 1)
  let body ← bodyFixture ctx "openai_responses_stream.json"
  expectNat ctx "openai-responses-stream-pending-limit.fixture_size" 120 fixture.size
  let smallControl := Llm.OpenAI.Responses.observeChunkProgress
    { maxPendingEventBytes := 4 } Llm.OpenAI.Responses.observeStart "data: x".toUTF8
  expect ctx "openai-responses-stream-pending-limit.breach_detector_control"
    (smallControl.breach == some (.pendingEventBytes 5 4))
  expectNat ctx "openai-responses-stream-pending-limit.breach_detector_control_prefix" 4
    smallControl.acceptedBytes
  let fullControl := Llm.OpenAI.Responses.observeChunkProgress
    { maxPendingEventBytes := limit } Llm.OpenAI.Responses.observeStart fixture
  expect ctx "openai-responses-stream-pending-limit.full_breach_control"
    (fullControl.breach == some (.pendingEventBytes (limit + 1) limit))
  expectNat ctx "openai-responses-stream-pending-limit.full_breach_prefix_control"
    validPrefix.size fullControl.acceptedBytes
  let controlSnap := Llm.OpenAI.Responses.observeEnd fullControl.state
  expect ctx "openai-responses-stream-pending-limit.usage_partial_control"
    (controlSnap.usage.availability == .partial &&
      controlSnap.usage.input == .known 14 &&
      controlSnap.usage.output == .known 6 &&
      controlSnap.usage.totalReported == .missing)
  expect ctx "openai-responses-stream-pending-limit.model_control"
    (controlSnap.observedModel == none)
  withRoute ctx {
      exchangeDeadlineMs := 5000
      maxInFlight := 1
      streamLimits := { maxPendingEventBytes := limit, maxResponseBytes := some 1024 } }
      fun port => do
    let rows : List (String × String × Bool) := [
      ("single", "openai-responses-stream-limit-single", false),
      ("crossing", "openai-responses-stream-limit-crossing", true)]
    for (row, scenario, crossing) in rows do
      removeIfExists (ctx.syncDir ++ "/openai-responses-limit-crossing-release")
      setScenario ctx scenario
      let before ← snapshotProviders ctx
      let beforeRecords ← ctx.records.get
      let request := rawOpenAIResponsesRequestAtPort ctx port body
      let response ←
        if crossing then
          match ← tcpIncrementalRawBounded port request
              (fun decoded => decoded == validPrefix)
              (IO.FS.writeFile
                (ctx.syncDir ++ "/openai-responses-limit-crossing-release") "go\n")
              false 4000 with
          | some (.ok bytes) => pure (parseStreamResponse bytes)
          | some (.error detail) =>
              recordFailure ctx s!"openai-responses-stream-pending-limit.{row}.transport: {detail}"
              pure {}
          | none =>
              recordFailure ctx s!"openai-responses-stream-pending-limit.{row}.settle_timeout"
              pure {}
        else
          match ← tcpExchangeRawBounded port request 4000 with
          | some (.ok bytes) => pure (parseStreamResponse bytes)
          | some (.error detail) =>
              recordFailure ctx s!"openai-responses-stream-pending-limit.{row}.transport: {detail}"
              pure {}
          | none =>
              recordFailure ctx s!"openai-responses-stream-pending-limit.{row}.settle_timeout"
              pure {}
      let label := "openai-responses-stream-pending-limit." ++ row
      expect ctx (label ++ ".head_present") response.headPresent
      expectNat ctx (label ++ ".status") 200 response.status
      expect ctx (label ++ ".chunked")
        (containsSubstr response.transferEncoding "chunked")
      expect ctx (label ++ ".prefix_only") (response.decoded == validPrefix)
      expectNat ctx (label ++ ".decoded_size") validPrefix.size response.decoded.size
      expect ctx (label ++ ".no_terminal_chunk") (!response.terminalChunk)
      expect ctx (label ++ ".incomplete") (!response.complete)
      expectOpenAIProviderSecretAbsent ctx label response.decoded
      expectDispatchedOpenAI ctx label before
      checkOpenAIResponsesStreamUpstreamRequest ctx label
        (before.upstreamRequests + 1) body
      let observed ← waitForCondition
        (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 1000
      expect ctx (label ++ ".record_observed") observed
      let afterRecords ← ctx.records.get
      expectNat ctx (label ++ ".record_count_delta") 1
        (afterRecords.size - beforeRecords.size)
      match afterRecords.toList.reverse with
      | record :: _ =>
          let breach := Llm.Limits.LimitBreach.pendingEventBytes (limit + 1) limit
          expect ctx (label ++ ".record_provider")
            (record.observation.provider == Llm.Deployment.ProviderId.openAI)
          expect ctx (label ++ ".record_operation")
            (record.observation.operation == .responses)
          expect ctx (label ++ ".record_model")
            (record.observation.observedModel == none)
          expect ctx (label ++ ".observation_limit_breach")
            (record.observation.outcome == .limitBreach breach)
          expect ctx (label ++ ".delivery_limit_breach")
            (record.delivery == Delivery.DeliveryOutcome.limitBreach breach)
          expect ctx (label ++ ".upstream_not_completed") (!record.upstreamCompleted)
          expectNat ctx (label ++ ".observation_response_bytes") validPrefix.size
            record.observation.responseBytes
          expectNat ctx (label ++ ".sse_events") 1 record.observation.sseEvents
          expect ctx (label ++ ".usage_partial")
            (record.observation.usage.availability == .partial)
          expect ctx (label ++ ".usage_input_known")
            (record.observation.usage.input == .known 14)
          expect ctx (label ++ ".usage_output_known")
            (record.observation.usage.output == .known 6)
          expect ctx (label ++ ".usage_total_missing")
            (record.observation.usage.totalReported == .missing)
          expect ctx (label ++ ".observation_not_truncated")
            (!record.observation.observationTruncated)
      | [] => recordFailure ctx (label ++ ".record_missing")

private def scenarioOpenAIResponsesStreamObservationTruncated (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let fixture ← bodyFixture ctx "responses/openai_responses_stream_observation_limit.sse"
  let bound : Nat := fixture.size - 5
  let body ← bodyFixture ctx "openai_responses_stream.json"
  expectNat ctx "openai-responses-stream-observation-truncated.fixture_size" 463 fixture.size
  let fullControl := Llm.OpenAI.Responses.observeEnd
    (Llm.OpenAI.Responses.observeChunk
      { maxPendingEventBytes := 1048576, maxResponseBytes := none }
      Llm.OpenAI.Responses.observeStart fixture)
  expect ctx "openai-responses-stream-observation-truncated.full_control_not_truncated"
    (!fullControl.observationTruncated)
  expect ctx "openai-responses-stream-observation-truncated.full_control_done"
    fullControl.done
  expectNat ctx "openai-responses-stream-observation-truncated.full_control_events" 3
    fullControl.eventCount
  let controlSnap :=
    Llm.OpenAI.Responses.observeEnd
      (Llm.OpenAI.Responses.observeChunk
        { maxPendingEventBytes := 1048576, maxResponseBytes := some bound }
        Llm.OpenAI.Responses.observeStart fixture)
  expect ctx "openai-responses-stream-observation-truncated.observation_truncated_control"
    controlSnap.observationTruncated
  expect ctx "openai-responses-stream-observation-truncated.hard_breach_absent_control"
    (controlSnap.breach == none)
  expect ctx "openai-responses-stream-observation-truncated.verified_completed_control"
    controlSnap.done
  expect ctx "openai-responses-stream-observation-truncated.classify_success_control"
    (Llm.OpenAI.Responses.classifyCleanEnd controlSnap == .success)
  expectNat ctx "openai-responses-stream-observation-truncated.observed_bytes_control" bound
    controlSnap.observedBytes
  expectNat ctx "openai-responses-stream-observation-truncated.event_count_control" 2
    controlSnap.eventCount
  expect ctx "openai-responses-stream-observation-truncated.usage_partial_control"
    (controlSnap.usage.availability == .partial &&
      controlSnap.usage.input == .known 12 &&
      controlSnap.usage.output == .known 6 &&
      controlSnap.usage.totalReported == .known 18)
  withRoute ctx {
      exchangeDeadlineMs := 5000
      maxInFlight := 1
      maxResponseBytes := 4096
      streamLimits := { maxPendingEventBytes := 1048576, maxResponseBytes := some bound } }
      fun port => do
    let fixtureStream ← bodyFixture ctx "responses/openai_responses_stream_observation_limit.sse"
    setScenario ctx "openai-responses-stream-observation-limit"
    let before ← snapshotProviders ctx
    let beforeRecords ← ctx.records.get
    let response ← sendStreamRawAtPort ctx port (rawOpenAIResponsesRequestAtPort ctx port body)
    let label := "openai-responses-stream-observation-truncated"
    assertOpenAIResponsesStreamSuccess ctx label response fixtureStream
      (expectedRequestId? := some "synthetic-responses-request-id-stream")
    expect ctx (label ++ ".full_bytes_delivered") (response.decoded == fixtureStream)
    expectDispatchedOpenAI ctx label before
    checkOpenAIResponsesStreamUpstreamRequest ctx label
      (before.upstreamRequests + 1) body
    let observed ← waitForCondition
      (do pure ((← ctx.records.get).size >= beforeRecords.size + 1)) 1000
    expect ctx (label ++ ".record_observed") observed
    let afterRecords ← ctx.records.get
    expectNat ctx (label ++ ".record_count_delta") 1
      (afterRecords.size - beforeRecords.size)
    match afterRecords.toList.reverse with
    | record :: _ =>
        expect ctx (label ++ ".record_provider")
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx (label ++ ".record_operation")
          (record.observation.operation == .responses)
        expect ctx (label ++ ".record_model")
          (record.observation.observedModel == some "gpt-synthetic-responses")
        expect ctx (label ++ ".observation_success")
          (record.observation.outcome == .success)
        expect ctx (label ++ ".observation_truncated")
          record.observation.observationTruncated
        expect ctx (label ++ ".delivery_delivered")
          (record.delivery == .delivered)
        expect ctx (label ++ ".upstream_completed") record.upstreamCompleted
        expectNat ctx (label ++ ".observation_response_bytes") bound
          record.observation.responseBytes
        expectNat ctx (label ++ ".sse_events") 2 record.observation.sseEvents
        expect ctx (label ++ ".usage_partial")
          (record.observation.usage.availability == .partial)
        expect ctx (label ++ ".usage_input_known")
          (record.observation.usage.input == .known 12)
        expect ctx (label ++ ".usage_output_known")
          (record.observation.usage.output == .known 6)
        expect ctx (label ++ ".usage_total_known")
          (record.observation.usage.totalReported == .known 18)
    | [] => recordFailure ctx (label ++ ".record_missing")

private def scenarioOpenAIResponsesStreamPrecommitErrors (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let streamBody ← bodyFixture ctx "openai_responses_stream.json"
  let streamRequestFor (body : ByteArray) : ByteArray :=
    buildRequest "POST" openAIResponsesPath "HTTP/1.1" (defaultHeaders ctx body) body
  let statusCases : List (String × String × Nat × String × String) := [
    ("openai-responses-stream-precommit.status-400", "openai-responses-status-400", 400,
      "synthetic_openai_responses_code", "invalid_request_error"),
    ("openai-responses-stream-precommit.status-422", "openai-responses-status-422", 422,
      "synthetic_openai_responses_code", "invalid_request_error"),
    ("openai-responses-stream-precommit.status-422-type-only",
      "openai-responses-status-422-type-only", 422, "synthetic_openai_responses_type",
      "invalid_request_error"),
    ("openai-responses-stream-precommit.status-400-unsafe-code",
      "openai-responses-status-400-unsafe-code", 400, "upstream_error",
      "invalid_request_error"),
    ("openai-responses-stream-precommit.status-429", "openai-responses-status-429", 429,
      "synthetic_openai_responses_code", "invalid_request_error"),
    ("openai-responses-stream-precommit.status-500", "openai-responses-status-500", 500,
      "synthetic_openai_responses_code", "server_error"),
    ("openai-responses-stream-precommit.status-500-long-code",
      "openai-responses-status-500-long-code", 500, "upstream_error", "server_error"),
    ("openai-responses-stream-precommit.status-503", "openai-responses-status-503", 503,
      "synthetic_openai_responses_code", "server_error"),
    ("openai-responses-stream-precommit.status-401", "openai-responses-status-401", 502,
      "upstream_credential_failed", "server_error"),
    ("openai-responses-stream-precommit.status-403", "openai-responses-status-403", 502,
      "upstream_credential_failed", "server_error")
  ]
  for (label, scenario, status, code, errorType) in statusCases do
    setScenario ctx scenario
    let before ← snapshotProviders ctx
    let response ← sendRaw ctx (streamRequestFor streamBody)
    assertOpenAIResponsesStreamError ctx label response status code errorType none
    expectDispatchedOpenAI ctx label before
    checkOpenAIResponsesStreamUpstreamRequest ctx label
      (before.upstreamRequests + 1) streamBody
  setScenario ctx "openai-responses-status-429-retry"
  let retryBefore ← snapshotProviders ctx
  let retryResponse ← sendRaw ctx (streamRequestFor streamBody)
  let retryLabel := "openai-responses-stream-precommit.status-429-retry"
  assertOpenAIResponsesStreamFiniteError ctx retryLabel retryResponse 429
    "synthetic_openai_responses_code" "invalid_request_error"
  expectHeader ctx retryLabel retryResponse "X-Request-Id"
    "synthetic-responses-request-id-429"
  expectHeader ctx retryLabel retryResponse "Retry-After" "120"
  expectDispatchedOpenAI ctx retryLabel retryBefore
  checkOpenAIResponsesStreamUpstreamRequest ctx retryLabel
    (retryBefore.upstreamRequests + 1) streamBody
  setScenario ctx "openai-responses-status-503-retry-date"
  let retry503Before ← snapshotProviders ctx
  let retry503Response ← sendRaw ctx (streamRequestFor streamBody)
  let retry503Label := "openai-responses-stream-precommit.status-503-retry-date"
  assertOpenAIResponsesStreamFiniteError ctx retry503Label retry503Response 503
    "synthetic_openai_responses_code" "server_error"
  expectHeader ctx retry503Label retry503Response "X-Request-Id"
    "synthetic-responses-request-id-503"
  expectHeader ctx retry503Label retry503Response "Retry-After"
    "Wed, 21 Oct 2026 07:28:00 GMT"
  expectDispatchedOpenAI ctx retry503Label retry503Before
  checkOpenAIResponsesStreamUpstreamRequest ctx retry503Label
    (retry503Before.upstreamRequests + 1) streamBody
  setScenario ctx "openai-responses-status-500-retry"
  let retry500Before ← snapshotProviders ctx
  let retry500Response ← sendRaw ctx (streamRequestFor streamBody)
  let retry500Label := "openai-responses-stream-precommit.status-500-retry"
  assertOpenAIResponsesStreamError ctx retry500Label retry500Response 500
    "synthetic_openai_responses_code" "server_error" none
  expectDispatchedOpenAI ctx retry500Label retry500Before
  checkOpenAIResponsesStreamUpstreamRequest ctx retry500Label
    (retry500Before.upstreamRequests + 1) streamBody
  for (label, scenario) in [
      ("openai-responses-stream-precommit.non-sse-200",
        "openai-responses-stream-non-sse-error"),
      ("openai-responses-stream-precommit.malformed-head",
        "openai-responses-stream-malformed-head")] do
    setScenario ctx scenario
    let before ← snapshotProviders ctx
    let response ← sendRaw ctx (streamRequestFor streamBody)
    assertOpenAIResponsesStreamError ctx label response 502 "upstream_failed"
      "server_error" none
    expectDispatchedOpenAI ctx label before
    checkOpenAIResponsesStreamUpstreamRequest ctx label
      (before.upstreamRequests + 1) streamBody
  withRoute ctx { exchangeDeadlineMs := 250 } fun port => do
    setScenario ctx "openai-responses-stream-slow-head"
    let before ← snapshotProviders ctx
    let request := rawOpenAIResponsesRequestAtPort ctx port streamBody
    let response ← match ← tcpExchangeRawBounded port request 3000 with
      | some (.ok bytes) => pure (parseResponse bytes)
      | some (.error detail) =>
          recordFailure ctx s!"openai-responses-stream-precommit.slow-head.transport: {detail}"
          pure {}
      | none =>
          recordFailure ctx "openai-responses-stream-precommit.slow-head.settle_timeout"
          pure {}
    let label := "openai-responses-stream-precommit.slow-head"
    assertOpenAIResponsesStreamError ctx label response 504
      "upstream_deadline_exceeded" "server_error" none
    expectDispatchedOpenAI ctx label before
    checkOpenAIResponsesStreamUpstreamRequest ctx label
      (before.upstreamRequests + 1) streamBody
  for mode in ["missing", "refused", "throw"] do
    ctx.openAIStoreMode.set mode
    setScenario ctx "openai-responses-stream-success"
    let before ← snapshotProviders ctx
    let response ← sendRaw ctx (streamRequestFor streamBody)
    let label := "openai-responses-stream-precommit.credential-" ++ mode
    assertOpenAIResponsesStreamError ctx label response 500 "provider_credential_failed"
      "server_error" none
    expectNat ctx (label ++ ".openai_credential_lookup_count")
      (before.openAILookups + 1) (← ctx.openAILookups.get)
    expectNat ctx (label ++ ".deepseek_credential_lookup_count")
      before.deepSeekLookups (← ctx.lookups.get)
    expectNat ctx (label ++ ".upstream_request_count")
      before.upstreamRequests (← stubRequestCount ctx)
  ctx.openAIStoreMode.set "ok"
  let unknownBody ← bodyFixture ctx "openai_responses_stream_unknown.json"
  setScenario ctx "openai-responses-success"
  let unknownBefore ← snapshotProviders ctx
  let unknownResponse ← sendRaw ctx (streamRequestFor unknownBody)
  let unknownLabel := "openai-responses-stream-precommit.unknown-deployment"
  assertOpenAIResponsesStreamError ctx unknownLabel unknownResponse 404
    "deployment_not_found" "invalid_request_error" none
  expectNoProviderProviders ctx unknownLabel unknownBefore

private def scenarioOpenAIResponsesDeadline (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let scenarioBefore ← snapshotProviders ctx
  let finiteBody ← bodyFixture ctx "openai_responses_finite.json"
  let streamBody ← bodyFixture ctx "openai_responses_stream.json"
  let holdFixture ← bodyFixture ctx "responses/openai_responses_stream_hold.sse"
  let successBody ← bodyFixture ctx "responses/openai_responses_finite.json"
  let streamSuccess ← bodyFixture ctx "responses/openai_responses_stream_success.sse"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let observer : Delivery.ExchangeObserver :=
    fun record => records.modify fun current => current.push record
  let deadlineConfig ← makeConfigWith ctx {
    exchangeDeadlineMs := 150
    maxInFlight := 1
    onExchange := some observer }
  withRouteServer ctx deadlineConfig fun server port => do
    setScenario ctx "openai-responses-deadline"
    let finiteBefore ← snapshotProviders ctx
    let finiteRecords ← records.get
    let finiteResponse ← exchangeParsedAtPort ctx "openai-responses-deadline.finite" port
      (rawOpenAIResponsesRequestAtPort ctx port finiteBody) 3000
    assertError ctx "openai-responses-deadline.finite" finiteResponse 504
      "upstream_deadline_exceeded" "server_error" none
    expectOpenAIProviderSecretAbsent ctx "openai-responses-deadline.finite"
      finiteResponse.body
    expectDispatchedOpenAI ctx "openai-responses-deadline.finite" finiteBefore
    checkUpstreamRequest ctx "openai-responses-deadline.finite"
      (finiteBefore.upstreamRequests + 1) finiteBody
      (expectedPath := "/v1/responses")
      (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
    match ← expectLocalRecordDelta ctx "openai-responses-deadline.finite" records
        finiteRecords.size with
    | some record =>
        expect ctx "openai-responses-deadline.finite.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-deadline.finite.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-deadline.finite.record_model"
          (record.observation.observedModel == none)
        expect ctx "openai-responses-deadline.finite.record_outcome_deadline"
          (record.observation.outcome == .deadline)
        expect ctx "openai-responses-deadline.finite.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-responses-deadline.finite.record_delivery_response_unconfirmed"
          (record.delivery == .responseUnconfirmed)
    | none => pure ()
    expect ctx "openai-responses-deadline.finite.permit_released"
      ((← Exchange.Runner.inFlightCount server.runner) == 0)
    setScenario ctx "openai-responses-stream-slow-head"
    let headBefore ← snapshotProviders ctx
    let headRecords ← records.get
    let headResponse ← exchangeParsedAtPort ctx "openai-responses-deadline.stream-head"
      port (rawOpenAIResponsesRequestAtPort ctx port streamBody) 3000
    assertOpenAIResponsesStreamFiniteError
      ctx "openai-responses-deadline.stream-head" headResponse 504
      "upstream_deadline_exceeded" "server_error"
    expectDispatchedOpenAI ctx "openai-responses-deadline.stream-head" headBefore
    checkOpenAIResponsesStreamUpstreamRequest
      ctx "openai-responses-deadline.stream-head"
      (headBefore.upstreamRequests + 1) streamBody
    match ← expectLocalRecordDelta ctx "openai-responses-deadline.stream-head"
        records headRecords.size with
    | some record =>
        expect ctx "openai-responses-deadline.stream-head.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-deadline.stream-head.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-deadline.stream-head.record_model"
          (record.observation.observedModel == none)
        expect ctx "openai-responses-deadline.stream-head.record_outcome_deadline"
          (record.observation.outcome == .deadline)
        expect ctx "openai-responses-deadline.stream-head.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-responses-deadline.stream-head.record_delivery_deadline"
          (record.delivery == .deadline)
    | none => pure ()
    expect ctx "openai-responses-deadline.stream-head.permit_released"
      ((← Exchange.Runner.inFlightCount server.runner) == 0)
    setScenario ctx "openai-responses-stream-hold"
    let bodyBefore ← snapshotProviders ctx
    let bodyRecords ← records.get
    let bodyResponse ←
      match ← tcpExchangeRawBounded port
          (rawOpenAIResponsesRequestAtPort ctx port streamBody) 3000 with
      | some (.ok bytes) => pure (parseStreamResponse bytes)
      | some (.error detail) =>
          recordFailure ctx
            s!"openai-responses-deadline.stream-body.transport: {detail}"
          pure {}
      | none =>
          recordFailure ctx "openai-responses-deadline.stream-body.settle_timeout"
          pure {}
    expect ctx "openai-responses-deadline.stream-body.head_present"
      bodyResponse.headPresent
    expectNat ctx "openai-responses-deadline.stream-body.status" 200 bodyResponse.status
    expect ctx "openai-responses-deadline.stream-body.chunked"
      (containsSubstr bodyResponse.transferEncoding "chunked")
    expect ctx "openai-responses-deadline.stream-body.first_chunk_delivered"
      (bodyResponse.decoded == holdFixture)
    expect ctx "openai-responses-deadline.stream-body.no_terminal_chunk"
      (!bodyResponse.terminalChunk)
    expect ctx "openai-responses-deadline.stream-body.incomplete"
      (!bodyResponse.complete)
    expectOpenAIProviderSecretAbsent ctx "openai-responses-deadline.stream-body"
      bodyResponse.decoded
    expectDispatchedOpenAI ctx "openai-responses-deadline.stream-body" bodyBefore
    checkOpenAIResponsesStreamUpstreamRequest
      ctx "openai-responses-deadline.stream-body"
      (bodyBefore.upstreamRequests + 1) streamBody
    match ← expectLocalRecordDelta ctx "openai-responses-deadline.stream-body"
        records bodyRecords.size with
    | some record =>
        expect ctx "openai-responses-deadline.stream-body.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-deadline.stream-body.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-deadline.stream-body.record_model"
          (record.observation.observedModel == some "gpt-synthetic-responses")
        expect ctx "openai-responses-deadline.stream-body.record_outcome_deadline"
          (record.observation.outcome == .deadline)
        expect ctx "openai-responses-deadline.stream-body.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-responses-deadline.stream-body.record_delivery_deadline"
          (record.delivery == .deadline)
        expect ctx "openai-responses-deadline.stream-body.usage_partial"
          (record.observation.usage.availability == .partial)
        expect ctx "openai-responses-deadline.stream-body.usage_input_known"
          (record.observation.usage.input == .known 5)
        expect ctx "openai-responses-deadline.stream-body.usage_output_known"
          (record.observation.usage.output == .known 4)
        expect ctx "openai-responses-deadline.stream-body.usage_total_known"
          (record.observation.usage.totalReported == .known 9)
    | none => pure ()
    expect ctx "openai-responses-deadline.stream-body.permit_released"
      ((← Exchange.Runner.inFlightCount server.runner) == 0)
    let controlRecords ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
    let controlObserver : Delivery.ExchangeObserver :=
      fun record => controlRecords.modify fun current => current.push record
    withRouteServer ctx (← makeConfigWith ctx {
        exchangeDeadlineMs := 5000
        maxInFlight := 1
        onExchange := some controlObserver }) fun _ controlPort => do
      setScenario ctx "openai-responses-success"
      let controlBefore ← snapshotProviders ctx
      let controlRecordsBefore ← controlRecords.get
      let controlFinite ← exchangeParsedAtPort
        ctx "openai-responses-deadline.control.finite" controlPort
        (rawOpenAIResponsesRequestAtPort ctx controlPort finiteBody) 3000
      assertSuccess ctx "openai-responses-deadline.control.finite" controlFinite
        successBody
      expectOpenAIProviderSecretAbsent ctx "openai-responses-deadline.control.finite"
        controlFinite.body
      expectDispatchedOpenAI ctx "openai-responses-deadline.control.finite"
        controlBefore
      checkUpstreamRequest ctx "openai-responses-deadline.control.finite"
        (controlBefore.upstreamRequests + 1) finiteBody
        (expectedPath := "/v1/responses")
        (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
      match ← expectLocalRecordDelta ctx "openai-responses-deadline.control.finite"
          controlRecords controlRecordsBefore.size with
      | some record =>
          expect ctx "openai-responses-deadline.control.finite.record_provider"
            (record.observation.provider == Llm.Deployment.ProviderId.openAI)
          expect ctx "openai-responses-deadline.control.finite.record_operation"
            (record.observation.operation == .responses)
          expect ctx "openai-responses-deadline.control.finite.record_model"
            (record.observation.observedModel == some "gpt-synthetic-responses")
          expect ctx "openai-responses-deadline.control.finite.record_success"
            (record.observation.outcome == .success)
          expect ctx "openai-responses-deadline.control.finite.upstream_completed"
            record.upstreamCompleted
          expect ctx "openai-responses-deadline.control.finite.record_delivery"
            (record.delivery == .responseUnconfirmed)
      | none => pure ()
      setScenario ctx "openai-responses-stream-success"
      let streamBefore ← snapshotProviders ctx
      let streamRecordsBefore ← controlRecords.get
      let controlStream ← sendStreamRawAtPort ctx controlPort
        (rawOpenAIResponsesRequestAtPort ctx controlPort streamBody)
      assertOpenAIResponsesStreamSuccess
        ctx "openai-responses-deadline.control.stream" controlStream streamSuccess
        (expectedRequestId? := some "synthetic-responses-request-id-stream")
      expectDispatchedOpenAI ctx "openai-responses-deadline.control.stream"
        streamBefore
      checkOpenAIResponsesStreamUpstreamRequest
        ctx "openai-responses-deadline.control.stream"
        (streamBefore.upstreamRequests + 1) streamBody
      match ← expectLocalRecordDelta ctx "openai-responses-deadline.control.stream"
          controlRecords streamRecordsBefore.size with
      | some record =>
          expect ctx "openai-responses-deadline.control.stream.record_provider"
            (record.observation.provider == Llm.Deployment.ProviderId.openAI)
          expect ctx "openai-responses-deadline.control.stream.record_operation"
            (record.observation.operation == .responses)
          expect ctx "openai-responses-deadline.control.stream.record_success"
            (record.observation.outcome == .success)
          expect ctx "openai-responses-deadline.control.stream.upstream_completed"
            record.upstreamCompleted
          expect ctx "openai-responses-deadline.control.stream.record_delivery"
            (record.delivery == .delivered)
      | none => pure ()
  expectNat ctx "openai-responses-deadline.deepseek_lookup_count"
    scenarioBefore.deepSeekLookups (← ctx.lookups.get)
  expectNat ctx "openai-responses-deadline.openai_lookup_count"
    (scenarioBefore.openAILookups + 5) (← ctx.openAILookups.get)
  expectNat ctx "openai-responses-deadline.upstream_request_count"
    (scenarioBefore.upstreamRequests + 5) (← stubRequestCount ctx)

private def scenarioOpenAIResponsesCapacity (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let body ← bodyFixture ctx "openai_responses_finite.json"
  let successBody ← bodyFixture ctx "responses/openai_responses_finite.json"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let observer : Delivery.ExchangeObserver :=
    fun record => records.modify fun current => current.push record
  withRouteServer ctx (← makeConfigWith ctx {
      maxInFlight := 1
      exchangeDeadlineMs := 5000
      onExchange := some observer }) fun server port => do
    removeIfExists (ctx.syncDir ++ "/openai-responses-capacity-release")
    setScenario ctx "openai-responses-slow-success"
    let before ← snapshotProviders ctx
    let beforeRecords ← records.get
    let firstTask ← IO.asTask
      (tcpExchangeRaw port (rawOpenAIResponsesRequestAtPort ctx port body))
      _root_.Task.Priority.dedicated
    let arrived ← waitForRequestCount ctx (before.upstreamRequests + 1) 2000
    expect ctx "openai-responses-capacity.first_dispatched" arrived
    let secondResponse ← exchangeParsedAtPort ctx "openai-responses-capacity.full" port
      (rawOpenAIResponsesRequestAtPort ctx port body) 3000
    assertError ctx "openai-responses-capacity.full" secondResponse 502
      "upstream_failed" "server_error" none
    expectNat ctx "openai-responses-capacity.full.deepseek_lookup_count"
      before.deepSeekLookups (← ctx.lookups.get)
    expectNat ctx "openai-responses-capacity.full.openai_lookup_count"
      (before.openAILookups + 1) (← ctx.openAILookups.get)
    expectNat ctx "openai-responses-capacity.full.upstream_request_count"
      (before.upstreamRequests + 1) (← stubRequestCount ctx)
    expectNat ctx "openai-responses-capacity.full.record_count_delta" 0
      ((← records.get).size - beforeRecords.size)
    expectNat ctx "openai-responses-capacity.full.in_flight_count" 1
      (← Exchange.Runner.inFlightCount server.runner)
    IO.FS.writeFile (ctx.syncDir ++ "/openai-responses-capacity-release") "go\n"
    let firstOutcome ← IO.wait firstTask
    match firstOutcome with
    | .ok (.ok bytes) =>
        assertSuccess ctx "openai-responses-capacity.first_success" (parseResponse bytes)
          successBody
    | .ok (.error detail) =>
        recordFailure ctx s!"openai-responses-capacity.first_success.transport: {detail}"
    | .error error =>
        recordFailure ctx s!"openai-responses-capacity.first_success.task: {error}"
    match ← expectLocalRecordDelta ctx "openai-responses-capacity.first_success" records
        beforeRecords.size with
    | some record =>
        expect ctx "openai-responses-capacity.first_success.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-capacity.first_success.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-capacity.first_success.record_outcome"
          (record.observation.outcome == .success)
        expect ctx "openai-responses-capacity.first_success.upstream_completed"
          record.upstreamCompleted
        expect ctx "openai-responses-capacity.first_success.record_delivery"
          (record.delivery == .responseUnconfirmed)
    | none => pure ()
    checkUpstreamRequest ctx "openai-responses-capacity.first_success"
      (before.upstreamRequests + 1) body (expectedPath := "/v1/responses")
      (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
    let inFlightZero ← waitForCondition
      (do pure ((← Exchange.Runner.inFlightCount server.runner) == 0)) 200
    expect ctx "openai-responses-capacity.first_success.permit_released" inFlightZero
    setScenario ctx "openai-responses-success"
    let controlBefore ← snapshotProviders ctx
    let controlRecords ← records.get
    let controlResponse ← exchangeParsedAtPort ctx "openai-responses-capacity.control"
      port (rawOpenAIResponsesRequestAtPort ctx port body) 3000
    assertSuccess ctx "openai-responses-capacity.control" controlResponse successBody
    expectOpenAIProviderSecretAbsent ctx "openai-responses-capacity.control"
      controlResponse.body
    expectDispatchedOpenAI ctx "openai-responses-capacity.control" controlBefore
    checkUpstreamRequest ctx "openai-responses-capacity.control"
      (controlBefore.upstreamRequests + 1) body
      (expectedPath := "/v1/responses")
      (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
    match ← expectLocalRecordDelta ctx "openai-responses-capacity.control" records
        controlRecords.size with
    | some record =>
        expect ctx "openai-responses-capacity.control.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-capacity.control.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-capacity.control.record_outcome"
          (record.observation.outcome == .success)
        expect ctx "openai-responses-capacity.control.upstream_completed"
          record.upstreamCompleted
    | none => pure ()
  let stoppedRecords ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let stoppedObserver : Delivery.ExchangeObserver :=
    fun record => stoppedRecords.modify fun current => current.push record
  let stoppedRunner ← Exchange.Runner.new (← makeConfigWith ctx {
    maxInFlight := 1
    exchangeDeadlineMs := 5000
    onExchange := some stoppedObserver })
  let stopReport ← Exchange.Runner.shutdown stoppedRunner
  expect ctx "openai-responses-capacity.stopped_runner.shutdown_complete"
    stopReport.complete
  let stoppedBefore ← snapshotProviders ctx
  let stoppedRecordsBefore ← stoppedRecords.get
  let refusedFinite ← Exchange.Runner.admitFinite stoppedRunner
  expect ctx "openai-responses-capacity.stopped_runner.finite_admission_refused"
    refusedFinite.isNone
  let refusedStreaming ← Exchange.Runner.admitStreaming stoppedRunner
  expect ctx "openai-responses-capacity.stopped_runner.streaming_admission_refused"
    refusedStreaming.isNone
  expect ctx "openai-responses-capacity.stopped_runner.refuses_reserve"
    (!(← Exchange.Runner.tryReserve stoppedRunner))
  expectNoProviderProviders ctx "openai-responses-capacity.stopped_runner" stoppedBefore
  expectNat ctx "openai-responses-capacity.stopped_runner.record_count_delta" 0
    ((← stoppedRecords.get).size - stoppedRecordsBefore.size)
  expectNat ctx "openai-responses-capacity.stopped_runner.in_flight_count" 0
    (← Exchange.Runner.inFlightCount stoppedRunner)

private def scenarioOpenAIResponsesHandoff (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let before ← snapshotProviders ctx
  let t0 : Nat := 1000000000
  let t50 := t0 + 50 * 1000000
  let t100 := t0 + 100 * 1000000
  let t150 := t0 + 150 * 1000000
  let nowRef ← IO.mkRef t0
  let detClock : LeanIn.Runtime.Clock := { ctx.clock with now := nowRef.get }
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let config ← makeConfigWith ctx {
    exchangeDeadlineMs := 600000
    maxInFlight := 2
    maxPendingHandoffs := 2
    handoffDeadlineMs := 100
    clock := some detClock
    onExchange := some (fun record => records.modify fun current => current.push record) }
  let runner ← Exchange.Runner.new config
  let owner ← Handoff.new detClock 100 2
  let testRunner : Exchange.Runner := { runner with handoff := owner }
  let deployments ← match buildDeployments ctx.stubPort with
    | .error error =>
        throw (IO.userError s!"openai-responses-handoff deployment build failed: {reprStr error}")
    | .ok deployments => pure deployments
  let registry ← match Llm.Deployment.DeploymentRegistry.ofList deployments with
    | .error error =>
        throw (IO.userError s!"openai-responses-handoff registry refused: {reprStr error}")
    | .ok registry => pure registry
  let clientConfig : LlmClientLeanin.ClientConfig := {
    deployments := registry
    requestLimits := { maxBodyBytes := maxBodyBytes }
    streamLimits := {}
    finiteMaxResponseBytes := maxResponseBytes
    maxResponseBytes := maxResponseBytes
    credentialStore := makeCredentialStore ctx.lookups ctx.storeMode
    openAICredentialStore := makeOpenAICredentialStore ctx.openAILookups ctx.openAIStoreMode
    hooks := ctx.hooks
    clock := ctx.clock
    caFile := some ctx.caFile
    serverName := none
    connectTimeout := Std.Time.Millisecond.Offset.ofNat 10000
    drainDeadlineMs := 5000 }
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let client := LlmClientLeanin.Client.new executor clientConfig
  let body ← bodyFixture ctx "openai_responses_stream.json"
  let input : Llm.Request.RequestInput := {
    provider := Llm.Deployment.ProviderId.openAI
    operation := .responses
    body := body
    nativeHeaders := [] }
  setScenario ctx "openai-responses-stream-hold"
  let driver : LeanIn.Task.Async Unit := do
    let openHandle (label : String) :
        LeanIn.Task.Async (Option LlmClientLeanin.ExchangeHandle) := do
      match ← LlmClientLeanin.Client.openExchange client input with
      | .error _ =>
          taskIO (recordFailure ctx (label ++ ".open_error"))
          pure none
      | .ok handle =>
          match ← LlmClientLeanin.ExchangeHandle.head handle with
          | .error _ =>
              taskIO (recordFailure ctx (label ++ ".head_error"))
              pure none
          | .ok head =>
              taskIO (expectNat ctx (label ++ ".head_status") 200 head.status)
              pure (some handle)
    let handleA? ← openHandle "openai-responses-handoff.handle_a"
    let handleB? ← openHandle "openai-responses-handoff.handle_b"
    match handleA?, handleB? with
    | some handleA, some handleB =>
        let exchangeIdA ← taskIO (Exchange.Runner.nextExchangeId runner)
        let exchangeIdB ← taskIO (Exchange.Runner.nextExchangeId runner)
        let ids? ← taskIO do
          let reservedA ← Exchange.Runner.tryReserve runner
          let reservedB ← Exchange.Runner.tryReserve runner
          let reservedThird ← Exchange.Runner.tryReserve runner
          expect ctx "openai-responses-handoff.reserve_a" reservedA
          expect ctx "openai-responses-handoff.reserve_b" reservedB
          expect ctx "openai-responses-handoff.reserve_full" (!reservedThird)
          let clockReadingA ← detClock.now
          expectNat ctx "openai-responses-handoff.clock_t0" t0 clockReadingA
          match ← Handoff.reserve owner with
          | none =>
              recordFailure ctx "openai-responses-handoff.reserve_ticket_a"
              pure none
          | some idA =>
              let depositedA ← Handoff.deposit owner idA exchangeIdA handleA
              expect ctx "openai-responses-handoff.deposit_a" depositedA
              nowRef.set t50
              let clockReadingB ← detClock.now
              expectNat ctx "openai-responses-handoff.clock_t50" t50 clockReadingB
              match ← Handoff.reserve owner with
              | none =>
                  recordFailure ctx "openai-responses-handoff.reserve_ticket_b"
                  pure none
              | some idB =>
                  let depositedB ← Handoff.deposit owner idB exchangeIdB handleB
                  expect ctx "openai-responses-handoff.deposit_b" depositedB
                  expect ctx "openai-responses-handoff.distinct_tickets" (idA != idB)
                  expect ctx "openai-responses-handoff.distinct_exchange_ids"
                    (exchangeIdA != exchangeIdB)
                  pure (some (idA, idB))
        match ids? with
        | none => pure ()
        | some (idA, idB) =>
            let reaped ← taskIO do
              nowRef.set t100
              Handoff.reapExpired owner
            let _ ← taskIO do
              let clockReadingA ← detClock.now
              expectNat ctx "openai-responses-handoff.clock_t100" t100 clockReadingA
              expectNat ctx "openai-responses-handoff.reap_a_count" 1 reaped.length
              match reaped with
              | [entryA] =>
                  expectNat ctx "openai-responses-handoff.reap_a_id" idA entryA.id
                  expectNat ctx "openai-responses-handoff.reap_a_exchange_id"
                    exchangeIdA entryA.exchangeId
                  expect ctx "openai-responses-handoff.reap_a_phase_pending"
                    (entryA.phase == .pending)
                  expectNat ctx "openai-responses-handoff.reap_a_expiry" t100
                    entryA.expiryNs
              | _ => recordFailure ctx "openai-responses-handoff.reap_a_shape"
              match ← Handoff.claim owner idA with
              | .refused => pure ()
              | _ => recordFailure ctx "openai-responses-handoff.claim_a_refused"
              let reapedAgain ← Handoff.reapExpired owner
              expectNat ctx "openai-responses-handoff.reap_b_live" 0
                reapedAgain.length
              match ← Handoff.claim owner idB with
              | .claimed entryB =>
                  expectNat ctx "openai-responses-handoff.claim_b_id" idB entryB.id
                  expectNat ctx "openai-responses-handoff.claim_b_exchange_id"
                    exchangeIdB entryB.exchangeId
                  expect ctx "openai-responses-handoff.claim_b_phase_claimed"
                    (entryB.phase == .claimed)
                  expectNat ctx "openai-responses-handoff.claim_b_expiry" t150
                    entryB.expiryNs
              | _ => recordFailure ctx "openai-responses-handoff.claim_b_claimed"
              nowRef.set t150
              let reapedAtB ← Handoff.reapExpired owner
              expectNat ctx "openai-responses-handoff.claimed_b_not_reaped" 0
                reapedAtB.length
              match ← Handoff.claim owner idB with
              | .refused => pure ()
              | _ => recordFailure ctx "openai-responses-handoff.second_claim_b_refused"
            let _ ← LlmClientLeanin.ExchangeHandle.cancel handleA
            let observationA ← LlmClientLeanin.ExchangeHandle.result handleA
            let _ ← taskIO do
              expect ctx "openai-responses-handoff.a_observation_cancelled"
                (observationA.outcome == .cancelled)
              Exchange.Runner.release testRunner
              Exchange.Runner.emitRecordOnly testRunner exchangeIdA observationA .notRun
              let afterA ← records.get
              expectNat ctx "openai-responses-handoff.a_record_delta" 1 afterA.size
              let aRecords := afterA.filter fun record =>
                record.exchangeId == exchangeIdA
              expectNat ctx "openai-responses-handoff.a_record_count" 1 aRecords.size
              match aRecords.toList with
              | [record] =>
                  expect ctx "openai-responses-handoff.a_record_provider"
                    (record.observation.provider == Llm.Deployment.ProviderId.openAI)
                  expect ctx "openai-responses-handoff.a_record_operation"
                    (record.observation.operation == .responses)
                  expect ctx "openai-responses-handoff.a_record_model"
                    (record.observation.observedModel == none)
                  expect ctx "openai-responses-handoff.a_record_outcome_cancelled"
                    (record.observation.outcome == .cancelled)
                  expect ctx "openai-responses-handoff.a_record_not_completed"
                    (!record.upstreamCompleted)
                  expect ctx "openai-responses-handoff.a_record_delivery_notRun"
                    (record.delivery == .notRun)
              | _ => recordFailure ctx "openai-responses-handoff.a_record_shape"
              let refillA1 ← Exchange.Runner.tryReserve runner
              let refillA2 ← Exchange.Runner.tryReserve runner
              expect ctx "openai-responses-handoff.a_one_release" refillA1
              expect ctx "openai-responses-handoff.a_refill_full" (!refillA2)
              Exchange.Runner.finalizeClaimed testRunner idA exchangeIdA observationA
                .notRun
              let afterFinalizeA ← records.get
              expectNat ctx "openai-responses-handoff.a_finalize_noop_records" 1
                afterFinalizeA.size
              let finalizeReserve ← Exchange.Runner.tryReserve runner
              expect ctx "openai-responses-handoff.a_finalize_noop_release"
                (!finalizeReserve)
            let _ ← LlmClientLeanin.ExchangeHandle.cancel handleB
            let observationB ← LlmClientLeanin.ExchangeHandle.result handleB
            let _ ← taskIO do
              expect ctx "openai-responses-handoff.b_observation_cancelled"
                (observationB.outcome == .cancelled)
              let beforeB ← records.get
              expectNat ctx "openai-responses-handoff.b_records_before_finalize" 1
                beforeB.size
              Exchange.Runner.finalizeClaimed testRunner idB exchangeIdB observationB
                .closedEarly
              let afterB ← records.get
              expectNat ctx "openai-responses-handoff.b_record_delta" 1
                (afterB.size - beforeB.size)
              let bRecords := afterB.filter fun record =>
                record.exchangeId == exchangeIdB
              expectNat ctx "openai-responses-handoff.b_record_count" 1 bRecords.size
              match bRecords.toList with
              | [record] =>
                  expect ctx "openai-responses-handoff.b_record_provider"
                    (record.observation.provider == Llm.Deployment.ProviderId.openAI)
                  expect ctx "openai-responses-handoff.b_record_operation"
                    (record.observation.operation == .responses)
                  expect ctx "openai-responses-handoff.b_record_model"
                    (record.observation.observedModel == none)
                  expect ctx "openai-responses-handoff.b_record_outcome_cancelled"
                    (record.observation.outcome == .cancelled)
                  expect ctx "openai-responses-handoff.b_record_not_completed"
                    (!record.upstreamCompleted)
                  expect ctx "openai-responses-handoff.b_record_delivery_closedEarly"
                    (record.delivery == .closedEarly)
              | _ => recordFailure ctx "openai-responses-handoff.b_record_shape"
              let ids := afterB.toList.map fun record => record.exchangeId
              expectNat ctx "openai-responses-handoff.two_distinct_exchange_ids" 2
                ids.eraseDups.length
              let refillB1 ← Exchange.Runner.tryReserve runner
              let refillB2 ← Exchange.Runner.tryReserve runner
              expect ctx "openai-responses-handoff.b_one_release" refillB1
              expect ctx "openai-responses-handoff.b_refill_full" (!refillB2)
              Exchange.Runner.finalizeClaimed testRunner idA exchangeIdA observationA
                .notRun
              Exchange.Runner.finalizeClaimed testRunner idB exchangeIdB observationB
                .closedEarly
              let afterRepeat ← records.get
              expectNat ctx "openai-responses-handoff.repeat_finalize_records" 2
                afterRepeat.size
              let repeatReserve ← Exchange.Runner.tryReserve runner
              expect ctx "openai-responses-handoff.repeat_finalize_no_release"
                (!repeatReserve)
            let _ ← taskIO (Exchange.Runner.shutdown runner)
            let _ ← taskIO do
              let afterShutdown ← records.get
              expectNat ctx "openai-responses-handoff.shutdown_records" 2
                afterShutdown.size
    | _, _ => pure ()
  let _ ← LeanIn.Runtime.runCarriers executor 1 driver
  let finalRecords ← records.get
  expectNat ctx "openai-responses-handoff.final_records" 2 finalRecords.size
  expectNat ctx "openai-responses-handoff.deepseek_lookup_count"
    before.deepSeekLookups (← ctx.lookups.get)
  expectNat ctx "openai-responses-handoff.openai_lookup_count"
    (before.openAILookups + 2) (← ctx.openAILookups.get)
  expectNat ctx "openai-responses-handoff.upstream_request_count"
    (before.upstreamRequests + 2) (← stubRequestCount ctx)
  checkOpenAIResponsesStreamUpstreamRequest ctx "openai-responses-handoff.request_a"
    (before.upstreamRequests + 1) body
  checkOpenAIResponsesStreamUpstreamRequest ctx "openai-responses-handoff.request_b"
    (before.upstreamRequests + 2) body

private def scenarioOpenAIResponsesStreamLateClaim (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let offset ← IO.mkRef (0 : Nat)
  let step ← IO.mkRef (1000000000 : Nat)
  let base := ctx.clock
  let jumping : LeanIn.Runtime.Clock := {
    base with
    now := do
      let increment ← step.get
      offset.modify fun current => current + increment
      let currentOffset ← offset.get
      let live ← base.now
      pure (live + currentOffset)
  }
  let config ← makeConfigWith ctx {
    exchangeDeadlineMs := 600000
    maxInFlight := 1
    maxPendingHandoffs := 1
    handoffDeadlineMs := 100
    clock := some jumping
    onExchange := some (fun record => records.modify fun current => current.push record) }
  withRouteServer ctx config fun server port => do
    setScenario ctx "openai-responses-stream-late-claim"
    let body ← bodyFixture ctx "openai_responses_stream.json"
    let before ← snapshotProviders ctx
    let beforeRecords ← records.get
    let request := rawOpenAIResponsesRequestAtPort ctx port body
    match ← tcpExchangeRawBounded port request 4000 with
    | none =>
        recordFailure ctx "openai-responses-stream-late-claim.settle_timeout"
    | some (.error detail) =>
        recordFailure ctx s!"openai-responses-stream-late-claim.transport: {detail}"
    | some (.ok bytes) =>
        let response := parseStreamResponse bytes
        expectNat ctx "openai-responses-stream-late-claim.status" 200 response.status
        expect ctx "openai-responses-stream-late-claim.head_present"
          response.headPresent
        expect ctx "openai-responses-stream-late-claim.chunked"
          (containsSubstr response.transferEncoding "chunked")
        expect ctx "openai-responses-stream-late-claim.decoded_empty"
          response.decoded.isEmpty
        expect ctx "openai-responses-stream-late-claim.no_terminal_chunk"
          (!response.terminalChunk)
        expect ctx "openai-responses-stream-late-claim.incomplete" (!response.complete)
    match ← expectLocalRecordDelta ctx "openai-responses-stream-late-claim" records
        beforeRecords.size with
    | some record =>
        expect ctx "openai-responses-stream-late-claim.delivery_notRun"
          (record.delivery == .notRun)
        expect ctx "openai-responses-stream-late-claim.observation_cancelled"
          (record.observation.outcome == .cancelled)
        expect ctx "openai-responses-stream-late-claim.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-responses-stream-late-claim.usage_unknown"
          (record.observation.usage.availability == .unknown)
        expect ctx "openai-responses-stream-late-claim.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-stream-late-claim.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-stream-late-claim.record_model"
          (record.observation.observedModel == none)
    | none => pure ()
    expectDispatchedOpenAI ctx "openai-responses-stream-late-claim" before
    checkOpenAIResponsesStreamUpstreamRequest ctx
      "openai-responses-stream-late-claim" (before.upstreamRequests + 1) body
    expect ctx "openai-responses-stream-late-claim.upstream_closed"
      (← waitForStubField ctx (before.upstreamRequests + 1) "peer_closed" "true" 400)
    let permitReleased ← waitForCondition
      (do pure ((← Exchange.Runner.inFlightCount server.runner) == 0)) 300
    expect ctx "openai-responses-stream-late-claim.permit_released" permitReleased
    expectNat ctx "openai-responses-stream-late-claim.single_upstream_request"
      (before.upstreamRequests + 1) (← stubRequestCount ctx)
    step.set 0
    setScenario ctx "openai-responses-stream-success"
    let fixture ← bodyFixture ctx "responses/openai_responses_stream_success.sse"
    let secondBefore ← snapshotProviders ctx
    let secondRecords ← records.get
    let secondResponse ← sendStreamRawAtPort ctx port
      (rawOpenAIResponsesRequestAtPort ctx port body)
    assertOpenAIResponsesStreamSuccess ctx
      "openai-responses-stream-late-claim.subsequent" secondResponse fixture
      (expectedRequestId? := some "synthetic-responses-request-id-stream")
    expectDispatchedOpenAI ctx "openai-responses-stream-late-claim.subsequent"
      secondBefore
    checkOpenAIResponsesStreamUpstreamRequest ctx
      "openai-responses-stream-late-claim.subsequent"
      (secondBefore.upstreamRequests + 1) body
    match ← expectLocalRecordDelta ctx "openai-responses-stream-late-claim.subsequent"
        records secondRecords.size with
    | some record =>
        expect ctx "openai-responses-stream-late-claim.subsequent.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-stream-late-claim.subsequent.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-stream-late-claim.subsequent.record_success"
          (record.observation.outcome == .success)
        expect ctx "openai-responses-stream-late-claim.subsequent.upstream_completed"
          record.upstreamCompleted
        expect ctx "openai-responses-stream-late-claim.subsequent.record_delivery"
          (record.delivery == .delivered)
    | none => pure ()
    let finalRecords ← records.get
    expectNat ctx "openai-responses-stream-late-claim.final_record_count" 2
      finalRecords.size
    let ids := finalRecords.toList.map fun record => record.exchangeId
    expectNat ctx "openai-responses-stream-late-claim.distinct_exchange_ids" 2
      ids.eraseDups.length
    expectNat ctx "openai-responses-stream-late-claim.final_upstream_requests"
      (before.upstreamRequests + 2) (← stubRequestCount ctx)
    expectNat ctx "openai-responses-stream-late-claim.final_openai_lookups"
      (before.openAILookups + 2) (← ctx.openAILookups.get)
    expectNat ctx "openai-responses-stream-late-claim.final_deepseek_lookups"
      before.deepSeekLookups (← ctx.lookups.get)

private def scenarioOpenAIResponsesStreamEarlyClose (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let holdFixture ← bodyFixture ctx "responses/openai_responses_stream_hold.sse"
  let fixture ← bodyFixture ctx "responses/openai_responses_stream_success.sse"
  let body ← bodyFixture ctx "openai_responses_stream.json"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let observer : Delivery.ExchangeObserver :=
    fun record => records.modify fun current => current.push record
  withRouteServer ctx (← makeConfigWith ctx {
      exchangeDeadlineMs := 5000
      maxInFlight := 1
      onExchange := some observer }) fun server port => do
    setScenario ctx "openai-responses-stream-hold"
    let before ← snapshotProviders ctx
    let beforeRecords ← records.get
    let request := rawOpenAIResponsesRequestAtPort ctx port body
    match ← tcpIncrementalRawBounded port request
        (fun decoded => decoded == holdFixture) (pure ()) true 4000 with
    | some (.ok bytes) =>
        let response := parseStreamResponse bytes
        expect ctx "openai-responses-stream-early-close.head_present"
          response.headPresent
        expectNat ctx "openai-responses-stream-early-close.status" 200 response.status
        expect ctx "openai-responses-stream-early-close.chunked"
          (containsSubstr response.transferEncoding "chunked")
        expect ctx "openai-responses-stream-early-close.prefix_delivered"
          (response.decoded == holdFixture)
        expect ctx "openai-responses-stream-early-close.no_terminal_chunk"
          (!response.terminalChunk)
        expect ctx "openai-responses-stream-early-close.incomplete"
          (!response.complete)
        expectOpenAIProviderSecretAbsent ctx "openai-responses-stream-early-close"
          response.decoded
    | some (.error detail) =>
        recordFailure ctx s!"openai-responses-stream-early-close.transport: {detail}"
    | none => recordFailure ctx "openai-responses-stream-early-close.settle_timeout"
    match ← expectLocalRecordDelta ctx "openai-responses-stream-early-close" records
        beforeRecords.size with
    | some record =>
        expect ctx "openai-responses-stream-early-close.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-stream-early-close.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-stream-early-close.record_model"
          (record.observation.observedModel == some "gpt-synthetic-responses")
        expect ctx "openai-responses-stream-early-close.observation_cancelled"
          (record.observation.outcome == .cancelled)
        expect ctx "openai-responses-stream-early-close.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-responses-stream-early-close.delivery_closed_early"
          (record.delivery == .closedEarly)
        expect ctx "openai-responses-stream-early-close.usage_partial"
          (record.observation.usage.availability == .partial)
        expect ctx "openai-responses-stream-early-close.usage_input_known"
          (record.observation.usage.input == .known 5)
        expect ctx "openai-responses-stream-early-close.usage_output_known"
          (record.observation.usage.output == .known 4)
        expect ctx "openai-responses-stream-early-close.usage_total_known"
          (record.observation.usage.totalReported == .known 9)
        expectNat ctx "openai-responses-stream-early-close.sse_events" 1
          record.observation.sseEvents
    | none => pure ()
    expectDispatchedOpenAI ctx "openai-responses-stream-early-close" before
    checkOpenAIResponsesStreamUpstreamRequest ctx
      "openai-responses-stream-early-close" (before.upstreamRequests + 1) body
    expect ctx "openai-responses-stream-early-close.upstream_closed_once"
      (← waitForStubField ctx (before.upstreamRequests + 1) "peer_closed" "true" 400)
    expectEq ctx "openai-responses-stream-early-close.upstream_stub_never_ended"
      "false" (← stubField ctx (before.upstreamRequests + 1) "stub_ended")
    let permitReleased ← waitForCondition
      (do pure ((← Exchange.Runner.inFlightCount server.runner) == 0)) 300
    expect ctx "openai-responses-stream-early-close.permit_released" permitReleased
    IO.sleep 120
    expectNat ctx "openai-responses-stream-early-close.single_record" 1
      (← records.get).size
    expectNat ctx "openai-responses-stream-early-close.single_upstream_request"
      (before.upstreamRequests + 1) (← stubRequestCount ctx)
    setScenario ctx "openai-responses-stream-success"
    let controlBefore ← snapshotProviders ctx
    let controlRecords ← records.get
    let controlResponse ← sendStreamRawAtPort ctx port
      (rawOpenAIResponsesRequestAtPort ctx port body)
    assertOpenAIResponsesStreamSuccess ctx
      "openai-responses-stream-early-close.control" controlResponse fixture
      (expectedRequestId? := some "synthetic-responses-request-id-stream")
    expectDispatchedOpenAI ctx "openai-responses-stream-early-close.control"
      controlBefore
    checkOpenAIResponsesStreamUpstreamRequest ctx
      "openai-responses-stream-early-close.control"
      (controlBefore.upstreamRequests + 1) body
    match ← expectLocalRecordDelta ctx "openai-responses-stream-early-close.control"
        records controlRecords.size with
    | some record =>
        expect ctx "openai-responses-stream-early-close.control.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-stream-early-close.control.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-stream-early-close.control.observation_success"
          (record.observation.outcome == .success)
        expect ctx "openai-responses-stream-early-close.control.upstream_completed"
          record.upstreamCompleted
        expect ctx "openai-responses-stream-early-close.control.delivery_delivered"
          (record.delivery == .delivered)
    | none => pure ()
    expect ctx "openai-responses-stream-early-close.control.permit_released"
      ((← Exchange.Runner.inFlightCount server.runner) == 0)

private def scenarioOpenAIResponsesStreamSibling (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let peerPath := ctx.fixturesDir ++ "/../stream-peer.bun.js"
  for name in ["orsib-a-request", "orsib-a-head-release", "orsib-b-release",
      "orsib-b-first-chunk", "orsib-a-reset", "orsib-b-capture",
      "orsib-b-first-chunk-sent"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  withRouteServer ctx (← makeConfigWith ctx {
      exchangeDeadlineMs := 5000
      maxInFlight := 2
      handoffDeadlineMs := 150
      maxPendingHandoffs := 4
      onExchange := some (fun record =>
        records.modify fun current => current.push record) }) fun _server port => do
    setScenario ctx "openai-responses-stream-sibling"
    let streamBody ← bodyFixture ctx "openai_responses_stream.json"
    let siblingBody ← bodyFixture ctx "openai_responses_stream_sibling.json"
    let streamFixture ← bodyFixture ctx "responses/openai_responses_stream_success.sse"
    let before ← snapshotProviders ctx
    let child ← IO.Process.spawn
      { cmd := "bun"
        args := #[peerPath, "openai-responses-sibling", toString port, ctx.fixturesDir,
          ctx.syncDir, openAIResponsesPath]
        stdout := .inherit
        stderr := .inherit }
    let firstObserved ← waitForPath (ctx.syncDir ++ "/orsib-b-first-chunk") 800
    expect ctx "openai-responses-stream-sibling.b_first_chunk_observed" firstObserved
    expectNat ctx "openai-responses-stream-sibling.records_before_a_reset" 0
      (← records.get).size
    let resetObserved ← waitForPath (ctx.syncDir ++ "/orsib-a-reset") 800
    expect ctx "openai-responses-stream-sibling.a_reset_observed" resetObserved
    let aReaped ← waitForCondition (do
        let current ← records.get
        pure (current.any fun record => record.delivery == .notRun)) 800
    expect ctx "openai-responses-stream-sibling.a_reaped" aReaped
    let recordsAfterA ← records.get
    expectNat ctx "openai-responses-stream-sibling.record_count_after_a" 1
      recordsAfterA.size
    match recordsAfterA.toList with
    | [aRecord] =>
        expect ctx "openai-responses-stream-sibling.a_delivery_notRun"
          (aRecord.delivery == .notRun)
        expect ctx "openai-responses-stream-sibling.a_upstream_not_completed"
          (!aRecord.upstreamCompleted)
        expect ctx "openai-responses-stream-sibling.a_observation_cancelled"
          (aRecord.observation.outcome == .cancelled)
        expect ctx "openai-responses-stream-sibling.a_record_provider"
          (aRecord.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-stream-sibling.a_record_operation"
          (aRecord.observation.operation == .responses)
        expect ctx "openai-responses-stream-sibling.a_record_model"
          (aRecord.observation.observedModel == none)
    | _ => recordFailure ctx "openai-responses-stream-sibling.a_record_shape"
    expectNat ctx "openai-responses-stream-sibling.stub_requests_after_a"
      (before.upstreamRequests + 2) (← stubRequestCount ctx)
    expectEq ctx "openai-responses-stream-sibling.b_upstream_not_ended_before_release"
      "false" (← stubField ctx (before.upstreamRequests + 1) "stub_ended")
    expectEq ctx "openai-responses-stream-sibling.b_upstream_not_closed_before_release"
      "false" (← stubField ctx (before.upstreamRequests + 1) "peer_closed")
    setScenario ctx "openai-responses-stream-success"
    let cBefore ← snapshotProviders ctx
    let cRecords ← records.get
    let cResponse ← sendStreamRawAtPort ctx port
      (rawOpenAIResponsesRequestAtPort ctx port streamBody)
    assertOpenAIResponsesStreamSuccess ctx "openai-responses-stream-sibling.c"
      cResponse streamFixture
      (expectedRequestId? := some "synthetic-responses-request-id-stream")
    expectDispatchedOpenAI ctx "openai-responses-stream-sibling.c" cBefore
    checkOpenAIResponsesStreamUpstreamRequest ctx "openai-responses-stream-sibling.c"
      (cBefore.upstreamRequests + 1) streamBody
    match ← expectLocalRecordDelta ctx "openai-responses-stream-sibling.c" records
        cRecords.size with
    | some record =>
        expect ctx "openai-responses-stream-sibling.c_record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-stream-sibling.c_record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-stream-sibling.c_record_success"
          (record.observation.outcome == .success)
        expect ctx "openai-responses-stream-sibling.c_upstream_completed"
          record.upstreamCompleted
        expect ctx "openai-responses-stream-sibling.c_record_delivery"
          (record.delivery == .delivered)
    | none => pure ()
    let recordsAfterC ← records.get
    expectNat ctx "openai-responses-stream-sibling.record_count_after_c" 2
      recordsAfterC.size
    expectEq ctx "openai-responses-stream-sibling.b_upstream_still_not_ended" "false"
      (← stubField ctx (before.upstreamRequests + 1) "stub_ended")
    IO.FS.writeFile (ctx.syncDir ++ "/orsib-b-release") "release\n"
    let peerExit ← child.wait
    expect ctx "openai-responses-stream-sibling.peer_exit_zero" (peerExit == 0)
    match ← readPeerCapture (ctx.syncDir ++ "/orsib-b-capture") with
    | some bytes =>
        let parsed := parseStreamResponse bytes
        assertOpenAIResponsesStreamSuccess ctx "openai-responses-stream-sibling.b"
          parsed streamFixture
          (expectedRequestId? := some "synthetic-responses-request-id-sibling")
    | none => recordFailure ctx "openai-responses-stream-sibling.b_capture_missing"
    let bRecords ← records.get
    expectNat ctx "openai-responses-stream-sibling.record_count_after_b" 3
      bRecords.size
    let cancelledRecords := bRecords.filter fun record =>
      record.delivery == .notRun
    let deliveredRecords := bRecords.filter fun record =>
      record.delivery == .delivered
    expectNat ctx "openai-responses-stream-sibling.cancelled_record_count" 1
      cancelledRecords.size
    expectNat ctx "openai-responses-stream-sibling.delivered_record_count" 2
      deliveredRecords.size
    expect ctx "openai-responses-stream-sibling.delivered_records_success"
      (deliveredRecords.all fun record =>
        record.observation.provider == Llm.Deployment.ProviderId.openAI &&
          record.observation.operation == .responses &&
          record.observation.observedModel == some "gpt-synthetic-responses" &&
          record.observation.outcome == .success && record.upstreamCompleted &&
          record.observation.usage.availability == .complete &&
          record.observation.usage.input == .known 12 &&
          record.observation.usage.output == .known 6)
    let ids := bRecords.toList.map fun record => record.exchangeId
    expectNat ctx "openai-responses-stream-sibling.distinct_exchange_ids" 3
      ids.eraseDups.length
    setScenario ctx "openai-responses-stream-success"
    let dBefore ← snapshotProviders ctx
    let dRecords ← records.get
    let dResponse ← sendStreamRawAtPort ctx port
      (rawOpenAIResponsesRequestAtPort ctx port streamBody)
    assertOpenAIResponsesStreamSuccess ctx "openai-responses-stream-sibling.d"
      dResponse streamFixture
      (expectedRequestId? := some "synthetic-responses-request-id-stream")
    expectDispatchedOpenAI ctx "openai-responses-stream-sibling.d" dBefore
    checkOpenAIResponsesStreamUpstreamRequest ctx "openai-responses-stream-sibling.d"
      (dBefore.upstreamRequests + 1) streamBody
    match ← expectLocalRecordDelta ctx "openai-responses-stream-sibling.d" records
        dRecords.size with
    | some record =>
        expect ctx "openai-responses-stream-sibling.d_record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-stream-sibling.d_record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-stream-sibling.d_record_success"
          (record.observation.outcome == .success)
        expect ctx "openai-responses-stream-sibling.d_delivery_delivered"
          (record.delivery == .delivered)
    | none => pure ()
    let finalRecords ← records.get
    expectNat ctx "openai-responses-stream-sibling.final_record_count" 4
      finalRecords.size
    let finalDelivered := finalRecords.filter fun record =>
      record.delivery == .delivered
    expectNat ctx "openai-responses-stream-sibling.final_delivered_count" 3
      finalDelivered.size
    let finalIds := finalRecords.toList.map fun record => record.exchangeId
    expectNat ctx "openai-responses-stream-sibling.final_distinct_exchange_ids" 4
      finalIds.eraseDups.length
    expectNat ctx "openai-responses-stream-sibling.deepseek_lookup_count"
      before.deepSeekLookups (← ctx.lookups.get)
    expectNat ctx "openai-responses-stream-sibling.openai_lookup_count"
      (before.openAILookups + 4) (← ctx.openAILookups.get)
    expectNat ctx "openai-responses-stream-sibling.upstream_request_count"
      (before.upstreamRequests + 4) (← stubRequestCount ctx)
    let firstBody ← requestBody ctx (before.upstreamRequests + 1)
    let secondBody ← requestBody ctx (before.upstreamRequests + 2)
    expect ctx "openai-responses-stream-sibling.first_request_is_b"
      (firstBody == some streamBody)
    expect ctx "openai-responses-stream-sibling.second_request_is_a"
      (secondBody == some siblingBody)
    checkOpenAIResponsesStreamUpstreamRequest ctx
      "openai-responses-stream-sibling.b_request"
      (before.upstreamRequests + 1) streamBody
    checkOpenAIResponsesStreamUpstreamRequest ctx
      "openai-responses-stream-sibling.a_request"
      (before.upstreamRequests + 2) siblingBody
    checkOpenAIResponsesStreamUpstreamRequest ctx
      "openai-responses-stream-sibling.c_request"
      (before.upstreamRequests + 3) streamBody
    checkOpenAIResponsesStreamUpstreamRequest ctx
      "openai-responses-stream-sibling.d_request"
      (before.upstreamRequests + 4) streamBody

private def scenarioOpenAIResponsesBoundedShutdown (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let holdFixture ← bodyFixture ctx "responses/openai_responses_stream_hold.sse"
  let finiteBody ← bodyFixture ctx "openai_responses_finite.json"
  let streamBody ← bodyFixture ctx "openai_responses_stream.json"
  for name in ["openai-responses-shutdown-role", "openai-responses-shutdown-finite-request",
      "openai-responses-shutdown-claimed-request",
      "openai-responses-shutdown-claimed-first-chunk-sent",
      "openai-responses-shutdown-observed-first-chunk", "openai-responses-release-finite"] do
    removeIfExists (ctx.syncDir ++ "/" ++ name)
  let config ← makeShutdownConfigWith ctx {
    maxInFlight := 2
    exchangeDeadlineMs := 30000
    handoffDeadlineMs := 5000
    maxPendingHandoffs := 4
    onExchange := some (fun record => records.modify fun current => current.push record) } 3000
  let server ← Route.start config 0 2
  let port := Route.socketPort server.address
  let before ← snapshotProviders ctx
  let obsBefore ← observeLane server
  checkLaneOwnership ctx "openai-responses-shutdown.before" obsBefore
  expectLaneCounts ctx "openai-responses-shutdown.before" 0 2 obsBefore
  setScenario ctx "openai-responses-shutdown-phases"
  IO.FS.writeFile (ctx.syncDir ++ "/openai-responses-shutdown-role") "finite\n"
  let finiteTask ← IO.asTask
    (tcpExchangeRaw port (rawOpenAIResponsesRequestAtPort ctx port finiteBody))
    _root_.Task.Priority.dedicated
  let finiteArrived ← waitForRequestCount ctx (before.upstreamRequests + 1) 2000
  expect ctx "openai-responses-shutdown.finite_dispatched" finiteArrived
  let finiteReady ← waitForPath
    (ctx.syncDir ++ "/openai-responses-shutdown-finite-request") 800
  expect ctx "openai-responses-shutdown.finite_ready" finiteReady
  IO.FS.writeFile (ctx.syncDir ++ "/openai-responses-shutdown-role") "claimed\n"
  let claimedTask ← IO.asTask
    (tcpIncrementalRaw port (rawOpenAIResponsesRequestAtPort ctx port streamBody)
      (fun decoded => decoded == holdFixture)
      (IO.FS.writeFile (ctx.syncDir ++ "/openai-responses-shutdown-observed-first-chunk")
        "observed\n")
      false)
    _root_.Task.Priority.dedicated
  let claimedArrived ← waitForRequestCount ctx (before.upstreamRequests + 2) 2000
  expect ctx "openai-responses-shutdown.claimed_dispatched" claimedArrived
  let claimedReady ← waitForPath
    (ctx.syncDir ++ "/openai-responses-shutdown-claimed-request") 800
  expect ctx "openai-responses-shutdown.claimed_ready" claimedReady
  let claimedChunkSent ← waitForPath
    (ctx.syncDir ++ "/openai-responses-shutdown-claimed-first-chunk-sent") 800
  expect ctx "openai-responses-shutdown.claimed_first_chunk_sent" claimedChunkSent
  let claimedObserved ← waitForPath
    (ctx.syncDir ++ "/openai-responses-shutdown-observed-first-chunk") 800
  expect ctx "openai-responses-shutdown.claimed_first_chunk_observed" claimedObserved
  expectNat ctx "openai-responses-shutdown.admitted_before_stop" 2
    (← Exchange.Runner.inFlightCount server.runner)
  let obsDuring ← observeLane server
  checkLaneOwnership ctx "openai-responses-shutdown.during" obsDuring
  expectLaneCounts ctx "openai-responses-shutdown.during" 2 2 obsDuring
  expectLaneCarrierStability ctx "openai-responses-shutdown.before_during" obsBefore
    obsDuring
  let stopTask ← IO.asTask (server.stop) _root_.Task.Priority.dedicated
  let stopOutcome ← waitTaskBounded stopTask 8000
  match stopOutcome with
  | none => recordFailure ctx "openai-responses-shutdown.stop_watchdog_expired"
  | some (.error taskError) =>
      recordFailure ctx s!"openai-responses-shutdown.stop_task_error: {taskError}"
  | some (.ok (.error stopError)) =>
      recordFailure ctx s!"openai-responses-shutdown.stop_error: {stopError}"
  | some (.ok (.ok ())) => pure ()
  expect ctx "openai-responses-shutdown.stop_returned"
    (match stopOutcome with
     | some (.ok (.ok ())) => true
     | _ => false)
  expectNat ctx "openai-responses-shutdown.in_flight_after_stop" 0
    (← Exchange.Runner.inFlightCount server.runner)
  expectNat ctx "openai-responses-shutdown.active_after_stop" 0
    (← Exchange.Runner.activeExchangeCount server.runner)
  expect ctx "openai-responses-shutdown.registry_empty_after_stop"
    ((← Exchange.Runner.shutdownRemainingIds server.runner) == [])
  expect ctx "openai-responses-shutdown.shutdown_incomplete_false"
    (!(← Exchange.Runner.shutdownIncomplete server.runner))
  let settled ← waitForCondition (do pure ((← records.get).size >= 2)) 400
  expect ctx "openai-responses-shutdown.records_settled" settled
  IO.sleep 150
  let finalRecords ← records.get
  expectNat ctx "openai-responses-shutdown.record_count" 2 finalRecords.size
  let finiteRecords := finalRecords.filter fun record =>
    record.delivery == .responseUnconfirmed
  let claimedRecords := finalRecords.filter fun record =>
    record.delivery == .closedEarly
  match finiteRecords.toList, claimedRecords.toList with
  | [finiteRec], [claimedRec] =>
      expect ctx "openai-responses-shutdown.finite_record_cancelled"
        (finiteRec.observation.provider == Llm.Deployment.ProviderId.openAI &&
          finiteRec.observation.operation == .responses &&
          finiteRec.observation.observedModel == none &&
          finiteRec.observation.outcome == .cancelled && !finiteRec.upstreamCompleted)
      expect ctx "openai-responses-shutdown.claimed_record_cancelled"
        (claimedRec.observation.provider == Llm.Deployment.ProviderId.openAI &&
          claimedRec.observation.operation == .responses &&
          claimedRec.observation.observedModel == some "gpt-synthetic-responses" &&
          claimedRec.observation.outcome == .cancelled && !claimedRec.upstreamCompleted)
      expect ctx "openai-responses-shutdown.distinct_exchange_ids"
        (finiteRec.exchangeId != claimedRec.exchangeId)
  | _, _ => recordFailure ctx "openai-responses-shutdown.record_shape"
  let anyUpstreamClosed (number : Nat) : IO Bool := do
    let peerClosed ← stubField ctx number "peer_closed"
    let stubEnded ← stubField ctx number "stub_ended"
    pure (peerClosed == "true" || stubEnded == "true")
  let allUpstreamClosed ← waitForCondition (do
    let first ← anyUpstreamClosed (before.upstreamRequests + 1)
    let second ← anyUpstreamClosed (before.upstreamRequests + 2)
    pure (first && second)) 600
  expect ctx "openai-responses-shutdown.upstream_all_closed" allUpstreamClosed
  expectNat ctx "openai-responses-shutdown.upstream_request_count"
    (before.upstreamRequests + 2) (← stubRequestCount ctx)
  checkUpstreamRequest ctx "openai-responses-shutdown.finite_request"
    (before.upstreamRequests + 1) finiteBody (expectedPath := "/v1/responses")
    (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
  checkOpenAIResponsesStreamUpstreamRequest ctx
    "openai-responses-shutdown.claimed_request"
    (before.upstreamRequests + 2) streamBody
  expectNat ctx "openai-responses-shutdown.deepseek_lookup_count"
    before.deepSeekLookups (← ctx.lookups.get)
  expectNat ctx "openai-responses-shutdown.openai_lookup_count"
    (before.openAILookups + 2) (← ctx.openAILookups.get)
  let secondShutdownOk ← try
      let _ ← Exchange.Runner.shutdown server.runner
      pure true
    catch error =>
      recordFailure ctx s!"openai-responses-shutdown.second_shutdown_error: {error}"
      pure false
  expect ctx "openai-responses-shutdown.second_shutdown_ok" secondShutdownOk
  IO.sleep 150
  expectNat ctx "openai-responses-shutdown.records_after_second_shutdown" 2
    (← records.get).size
  expectNat ctx "openai-responses-shutdown.in_flight_after_second_shutdown" 0
    (← Exchange.Runner.inFlightCount server.runner)
  expectNat ctx "openai-responses-shutdown.upstream_requests_after_second_shutdown"
    (before.upstreamRequests + 2) (← stubRequestCount ctx)
  IO.FS.writeFile (ctx.syncDir ++ "/openai-responses-release-finite") "release\n"
  let _ ← waitTaskBounded finiteTask 2000
  let _ ← waitTaskBounded claimedTask 2000

private def scenarioOpenAIResponsesBoundedShutdownIncomplete (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let runnerRecords ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let runnerConfig ← makeShutdownConfigWith ctx {
    maxInFlight := 2
    exchangeDeadlineMs := 30000
    onExchange := some (fun record =>
      runnerRecords.modify fun current => current.push record) } 50
  let runner ← Exchange.Runner.new runnerConfig
  match ← Exchange.Runner.admitFinite runner with
  | none => recordFailure ctx "openai-responses-shutdown-incomplete.runner.admit_failed"
  | some id =>
      expect ctx "openai-responses-shutdown-incomplete.runner.admission_active_before"
        (← Exchange.Runner.admissionActive runner id)
      let shutdownTask ← IO.asTask (Exchange.Runner.shutdown runner)
        _root_.Task.Priority.dedicated
      match ← waitTaskBounded shutdownTask 2000 with
      | none =>
          recordFailure ctx "openai-responses-shutdown-incomplete.runner.shutdown_watchdog"
      | some (.error taskError) =>
          recordFailure ctx
            s!"openai-responses-shutdown-incomplete.runner.task_error: {taskError}"
      | some (.ok report) =>
          expect ctx "openai-responses-shutdown-incomplete.runner.report_incomplete"
            (!report.complete)
          expect ctx "openai-responses-shutdown-incomplete.runner.remaining_is_admitted"
            (report.remaining == [id])
          expectNat ctx "openai-responses-shutdown-incomplete.runner.remaining_count" 1
            report.remainingCount
          let diagnostic := Exchange.ShutdownReport.diagnostic report
          expect ctx
            "openai-responses-shutdown-incomplete.runner.diagnostic_names_incomplete"
            (containsSubstr diagnostic "incomplete gateway shutdown")
          expect ctx "openai-responses-shutdown-incomplete.runner.diagnostic_names_count"
            (containsSubstr diagnostic "1")
          expect ctx "openai-responses-shutdown-incomplete.runner.diagnostic_names_id"
            (containsSubstr diagnostic (toString id))
          expect ctx "openai-responses-shutdown-incomplete.runner.diagnostic_bounded"
            (!diagnostic.isEmpty && diagnostic.length < 512)
          expect ctx "openai-responses-shutdown-incomplete.runner.last_report_matches"
            (match ← Exchange.Runner.lastShutdownReport runner with
             | some stored =>
                 stored.complete == report.complete &&
                   stored.remaining == report.remaining
             | none => false)
          expect ctx "openai-responses-shutdown-incomplete.runner.shutdown_incomplete"
            (← Exchange.Runner.shutdownIncomplete runner)
          expectNat ctx "openai-responses-shutdown-incomplete.runner.incomplete_count" 1
            (← Exchange.Runner.shutdownIncompleteCount runner)
          expect ctx "openai-responses-shutdown-incomplete.runner.remaining_ids"
            ((← Exchange.Runner.shutdownRemainingIds runner) == [id])
          expect ctx "openai-responses-shutdown-incomplete.runner.admission_active"
            (← Exchange.Runner.admissionActive runner id)
          expectNat ctx "openai-responses-shutdown-incomplete.runner.in_flight" 1
            (← Exchange.Runner.inFlightCount runner)
          expectNat ctx "openai-responses-shutdown-incomplete.runner.record_count" 0
            (← runnerRecords.get).size
      try
        Exchange.Runner.settleAdmittedNoObservation runner id
        let _ ← Exchange.Runner.shutdown runner
        pure ()
      catch _ => pure ()
  let routeRecords ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let routeConfig ← makeShutdownConfigWith ctx {
    maxInFlight := 2
    exchangeDeadlineMs := 30000
    onExchange := some (fun record =>
      routeRecords.modify fun current => current.push record) } 50
  let server ← Route.start routeConfig 0 2
  match ← Exchange.Runner.admitStreaming server.runner with
  | none => recordFailure ctx "openai-responses-shutdown-incomplete.route.admit_failed"
  | some id =>
      expect ctx "openai-responses-shutdown-incomplete.route.admission_active_before"
        (← Exchange.Runner.admissionActive server.runner id)
      let stopTask ← IO.asTask (server.stop) _root_.Task.Priority.dedicated
      match ← waitTaskBounded stopTask 3000 with
      | none =>
          recordFailure ctx "openai-responses-shutdown-incomplete.route.stop_watchdog"
      | some (.error taskError) =>
          recordFailure ctx
            s!"openai-responses-shutdown-incomplete.route.task_error: {taskError}"
      | some (.ok (.ok ())) =>
          recordFailure ctx "openai-responses-shutdown-incomplete.route.stop_returned_ok"
      | some (.ok (.error (.userError message))) =>
          expect ctx
            "openai-responses-shutdown-incomplete.route.message_names_incomplete"
            (containsSubstr message "incomplete gateway shutdown")
          expect ctx "openai-responses-shutdown-incomplete.route.message_names_count"
            (containsSubstr message "1")
          expect ctx "openai-responses-shutdown-incomplete.route.message_names_id"
            (containsSubstr message (toString id))
      | some (.ok (.error stopError)) =>
          recordFailure ctx
            s!"openai-responses-shutdown-incomplete.route.unexpected_error: {stopError}"
      match ← Route.GatewayServer.lastShutdownReport server with
      | some report =>
          expect ctx "openai-responses-shutdown-incomplete.route.report_incomplete"
            (!report.complete)
          expect ctx "openai-responses-shutdown-incomplete.route.remaining_is_admitted"
            (report.remaining == [id])
          expectNat ctx "openai-responses-shutdown-incomplete.route.remaining_count" 1
            report.remainingCount
      | none =>
          recordFailure ctx "openai-responses-shutdown-incomplete.route.last_report_missing"
      expect ctx "openai-responses-shutdown-incomplete.route.shutdown_incomplete"
        (← Route.GatewayServer.shutdownIncomplete server)
      expectNat ctx "openai-responses-shutdown-incomplete.route.incomplete_count" 1
        (← Route.GatewayServer.shutdownIncompleteCount server)
      expect ctx "openai-responses-shutdown-incomplete.route.remaining_ids"
        ((← Route.GatewayServer.shutdownRemainingIds server) == [id])
      expect ctx "openai-responses-shutdown-incomplete.route.admission_active"
        (← Exchange.Runner.admissionActive server.runner id)
      expectNat ctx "openai-responses-shutdown-incomplete.route.in_flight" 1
        (← Exchange.Runner.inFlightCount server.runner)
      expectNat ctx "openai-responses-shutdown-incomplete.route.record_count" 0
        (← routeRecords.get).size
      try
        Exchange.Runner.settleAdmittedNoObservation server.runner id
        let _ ← Exchange.Runner.shutdown server.runner
        pure ()
      catch _ => pure ()

private def scenarioOpenAIResponsesFiniteRecords (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let body ← bodyFixture ctx "openai_responses_finite.json"
  let successBody ← bodyFixture ctx "responses/openai_responses_finite.json"
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let observer : Delivery.ExchangeObserver :=
    fun record => records.modify fun current => current.push record
  let globalBefore ← ctx.records.get
  withRouteServer ctx (← makeConfigWith ctx {
      maxInFlight := 2
      exchangeDeadlineMs := 5000
      onExchange := some observer }) fun _server port => do
    setScenario ctx "openai-responses-success"
    let before ← snapshotProviders ctx
    let beforeRecords ← records.get
    let response ← exchangeParsedAtPort ctx "openai-responses-finite-records.success" port
      (rawOpenAIResponsesRequestAtPort ctx port body) 3000
    assertSuccess ctx "openai-responses-finite-records.success" response successBody
    expectOpenAIProviderSecretAbsent ctx "openai-responses-finite-records.success"
      response.body
    expectDispatchedOpenAI ctx "openai-responses-finite-records.success" before
    checkUpstreamRequest ctx "openai-responses-finite-records.success"
      (before.upstreamRequests + 1) body (expectedPath := "/v1/responses")
      (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
    let firstId? ← match ← expectLocalRecordDelta ctx
        "openai-responses-finite-records.success" records beforeRecords.size with
      | some record =>
          expect ctx "openai-responses-finite-records.success.record_provider"
            (record.observation.provider == Llm.Deployment.ProviderId.openAI)
          expect ctx "openai-responses-finite-records.success.record_operation"
            (record.observation.operation == .responses)
          expect ctx "openai-responses-finite-records.success.record_model"
            (record.observation.observedModel == some "gpt-synthetic-responses")
          expect ctx "openai-responses-finite-records.success.record_outcome_success"
            (record.observation.outcome == .success)
          expect ctx "openai-responses-finite-records.success.usage_complete"
            (record.observation.usage.availability == .complete)
          expect ctx "openai-responses-finite-records.success.usage_input_known"
            (record.observation.usage.input == .known 9)
          expect ctx "openai-responses-finite-records.success.usage_output_known"
            (record.observation.usage.output == .known 4)
          expect ctx "openai-responses-finite-records.success.usage_total_known"
            (record.observation.usage.totalReported == .known 13)
          expect ctx "openai-responses-finite-records.success.usage_cache_known"
            (record.observation.usage.cacheRead == .known 2)
          expect ctx "openai-responses-finite-records.success.usage_reasoning_known"
            (record.observation.usage.reasoning == .known 1)
          expect ctx "openai-responses-finite-records.success.upstream_completed"
            record.upstreamCompleted
          expect ctx "openai-responses-finite-records.success.delivery_response_unconfirmed"
            (record.delivery == .responseUnconfirmed)
          expectRecordPayloadFreeResponses ctx "openai-responses-finite-records.success"
            record
          pure (some record.exchangeId)
      | none => pure none
    setScenario ctx "openai-responses-status-400"
    let errorBefore ← snapshotProviders ctx
    let errorRecords ← records.get
    let errorResponse ← exchangeParsedAtPort
      ctx "openai-responses-finite-records.provider-error" port
      (rawOpenAIResponsesRequestAtPort ctx port body) 3000
    assertError ctx "openai-responses-finite-records.provider-error" errorResponse 400
      "synthetic_openai_responses_code" "invalid_request_error" none
    expectOpenAIProviderSecretAbsent ctx
      "openai-responses-finite-records.provider-error" errorResponse.body
    expectDispatchedOpenAI ctx "openai-responses-finite-records.provider-error"
      errorBefore
    checkUpstreamRequest ctx "openai-responses-finite-records.provider-error"
      (errorBefore.upstreamRequests + 1) body (expectedPath := "/v1/responses")
      (expectedAuthorization := "Bearer " ++ openAIProviderSecret)
    match ← expectLocalRecordDelta ctx
        "openai-responses-finite-records.provider-error" records errorRecords.size with
    | some record =>
        expect ctx "openai-responses-finite-records.provider-error.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-finite-records.provider-error.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-finite-records.provider-error.record_outcome"
          (record.observation.outcome == .providerError (some 400) none)
        expect ctx "openai-responses-finite-records.provider-error.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-responses-finite-records.provider-error.delivery"
          (record.delivery == .responseUnconfirmed)
        expectRecordPayloadFreeResponses ctx
          "openai-responses-finite-records.provider-error" record
        match firstId? with
        | some firstId =>
            expect ctx "openai-responses-finite-records.provider-error.distinct_id"
              (record.exchangeId != firstId)
        | none => pure ()
    | none => pure ()
    let headers := defaultHeadersAtPort port body
    setScenario ctx "openai-responses-success"
    let refusalBeforeAuth ← snapshotProviders ctx
    let refusalRecordsAuth ← records.get
    let missingAuthRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
      (removeHeader headers "Authorization") body
    let authResponse ← exchangeParsedAtPort
      ctx "openai-responses-finite-records.no-record-auth" port missingAuthRequest 3000
    assertError ctx "openai-responses-finite-records.no-record-auth" authResponse 401
      "unauthorized" "authentication_error" none
    expectNoProviderProviders ctx "openai-responses-finite-records.no-record-auth"
      refusalBeforeAuth
    expectNat ctx "openai-responses-finite-records.no-record-auth.record_delta" 0
      ((← records.get).size - refusalRecordsAuth.size)
    let invalidBody ← bodyFixture ctx "invalid_json.json"
    let invalidHeaders := defaultHeadersAtPort port invalidBody
    let invalidRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
      invalidHeaders invalidBody
    let refusalBeforeAdmission ← snapshotProviders ctx
    let refusalRecordsAdmission ← records.get
    let admissionResponse ← exchangeParsedAtPort
      ctx "openai-responses-finite-records.no-record-admission" port invalidRequest 3000
    assertError ctx "openai-responses-finite-records.no-record-admission"
      admissionResponse 400 "invalid_json" "invalid_request_error" none
    expectNoProviderProviders ctx "openai-responses-finite-records.no-record-admission"
      refusalBeforeAdmission
    expectNat ctx "openai-responses-finite-records.no-record-admission.record_delta" 0
      ((← records.get).size - refusalRecordsAdmission.size)
    let unknownBody ← bodyFixture ctx "openai_responses_unknown.json"
    let unknownRequest := buildRequest "POST" openAIResponsesPath "HTTP/1.1"
      (defaultHeadersAtPort port unknownBody) unknownBody
    let refusalBeforeDeployment ← snapshotProviders ctx
    let refusalRecordsDeployment ← records.get
    let deploymentResponse ← exchangeParsedAtPort
      ctx "openai-responses-finite-records.no-record-deployment" port unknownRequest 3000
    assertError ctx "openai-responses-finite-records.no-record-deployment"
      deploymentResponse 404 "deployment_not_found" "invalid_request_error" none
    expectNoProviderProviders ctx "openai-responses-finite-records.no-record-deployment"
      refusalBeforeDeployment
    expectNat ctx "openai-responses-finite-records.no-record-deployment.record_delta" 0
      ((← records.get).size - refusalRecordsDeployment.size)
    for mode in ["missing", "refused", "throw"] do
      ctx.openAIStoreMode.set mode
      setScenario ctx "openai-responses-success"
      let label := "openai-responses-finite-records.no-record-credential-" ++ mode
      let credBefore ← snapshotProviders ctx
      let credRecords ← records.get
      let credResponse ← exchangeParsedAtPort ctx label port
        (rawOpenAIResponsesRequestAtPort ctx port body) 3000
      assertError ctx label credResponse 500 "provider_credential_failed"
        "server_error" none
      expectNat ctx (label ++ ".deepseek_lookup_count") credBefore.deepSeekLookups
        (← ctx.lookups.get)
      expectNat ctx (label ++ ".openai_lookup_count")
        (credBefore.openAILookups + 1) (← ctx.openAILookups.get)
      expectNat ctx (label ++ ".upstream_request_count")
        credBefore.upstreamRequests (← stubRequestCount ctx)
      expectNat ctx (label ++ ".record_delta") 0
        ((← records.get).size - credRecords.size)
    ctx.openAIStoreMode.set "ok"
  expectNat ctx "openai-responses-finite-records.default_observer_untouched" 0
    ((← ctx.records.get).size - globalBefore.size)
  let timeoutRecords ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let timeoutObserver : Delivery.ExchangeObserver :=
    fun record => timeoutRecords.modify fun current => current.push record
  withRouteServer ctx (← makeConfigWith ctx {
      maxInFlight := 1
      exchangeDeadlineMs := 150
      onExchange := some timeoutObserver }) fun _server port => do
    setScenario ctx "openai-responses-deadline"
    let before ← snapshotProviders ctx
    let beforeRecords ← timeoutRecords.get
    let response ← exchangeParsedAtPort ctx "openai-responses-finite-records.timeout"
      port (rawOpenAIResponsesRequestAtPort ctx port body) 3000
    assertError ctx "openai-responses-finite-records.timeout" response 504
      "upstream_deadline_exceeded" "server_error" none
    expectOpenAIProviderSecretAbsent ctx "openai-responses-finite-records.timeout"
      response.body
    expectDispatchedOpenAI ctx "openai-responses-finite-records.timeout" before
    match ← expectLocalRecordDelta ctx "openai-responses-finite-records.timeout"
        timeoutRecords beforeRecords.size with
    | some record =>
        expect ctx "openai-responses-finite-records.timeout.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-finite-records.timeout.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-finite-records.timeout.record_outcome"
          (record.observation.outcome == .deadline)
        expect ctx "openai-responses-finite-records.timeout.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-responses-finite-records.timeout.delivery"
          (record.delivery == .responseUnconfirmed)
        expectRecordPayloadFreeResponses ctx "openai-responses-finite-records.timeout"
          record
    | none => pure ()

private def scenarioOpenAIResponsesStreamRecords (ctx : CheckState) : IO Unit := do
  ctx.openAIStoreMode.set "ok"
  ctx.storeMode.set "ok"
  let streamBody ← bodyFixture ctx "openai_responses_stream.json"
  let successFixture ← bodyFixture ctx "responses/openai_responses_stream_success.sse"
  let noCompletionFixture ← bodyFixture ctx "responses/openai_responses_stream_no_terminal.sse"
  let limitFixture ← bodyFixture ctx "responses/openai_responses_stream_limit_pending.sse"
  let validPrefix := limitFixture.extract 0 (limitFixture.size - 1)
  let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
  let observer : Delivery.ExchangeObserver :=
    fun record => records.modify fun current => current.push record
  let globalBefore ← ctx.records.get
  withRouteServer ctx (← makeConfigWith ctx {
      maxInFlight := 1
      exchangeDeadlineMs := 5000
      onExchange := some observer }) fun _server port => do
    setScenario ctx "openai-responses-stream-success"
    let successBefore ← snapshotProviders ctx
    let successRecords ← records.get
    let successResponse ← sendStreamRawAtPort ctx port
      (rawOpenAIResponsesRequestAtPort ctx port streamBody)
    assertOpenAIResponsesStreamSuccess ctx "openai-responses-stream-records.success"
      successResponse successFixture
      (expectedRequestId? := some "synthetic-responses-request-id-stream")
    expectDispatchedOpenAI ctx "openai-responses-stream-records.success" successBefore
    checkOpenAIResponsesStreamUpstreamRequest ctx
      "openai-responses-stream-records.success"
      (successBefore.upstreamRequests + 1) streamBody
    let firstId? ← match ← expectLocalRecordDelta ctx
        "openai-responses-stream-records.success" records successRecords.size with
      | some record =>
          expect ctx "openai-responses-stream-records.success.record_provider"
            (record.observation.provider == Llm.Deployment.ProviderId.openAI)
          expect ctx "openai-responses-stream-records.success.record_operation"
            (record.observation.operation == .responses)
          expect ctx "openai-responses-stream-records.success.record_model"
            (record.observation.observedModel == some "gpt-synthetic-responses")
          expect ctx "openai-responses-stream-records.success.record_outcome_success"
            (record.observation.outcome == .success)
          expect ctx "openai-responses-stream-records.success.upstream_completed"
            record.upstreamCompleted
          expect ctx "openai-responses-stream-records.success.delivery_delivered"
            (record.delivery == .delivered)
          expectRecordPayloadFreeResponses ctx
            "openai-responses-stream-records.success" record
          pure (some record.exchangeId)
      | none => pure none
    setScenario ctx "openai-responses-stream-no-completion"
    let eofBefore ← snapshotProviders ctx
    let eofRecords ← records.get
    let eofResponse ← sendStreamRawAtPort ctx port
      (rawOpenAIResponsesRequestAtPort ctx port streamBody)
    expect ctx "openai-responses-stream-records.eof.head_present"
      eofResponse.headPresent
    expectNat ctx "openai-responses-stream-records.eof.status" 200 eofResponse.status
    expect ctx "openai-responses-stream-records.eof.chunked"
      (containsSubstr eofResponse.transferEncoding "chunked")
    expect ctx "openai-responses-stream-records.eof.decoded_bytes"
      (eofResponse.decoded == noCompletionFixture)
    expect ctx "openai-responses-stream-records.eof.no_terminal_chunk"
      (!eofResponse.terminalChunk)
    expect ctx "openai-responses-stream-records.eof.incomplete" (!eofResponse.complete)
    expectDispatchedOpenAI ctx "openai-responses-stream-records.eof" eofBefore
    checkOpenAIResponsesStreamUpstreamRequest ctx
      "openai-responses-stream-records.eof" (eofBefore.upstreamRequests + 1) streamBody
    match ← expectLocalRecordDelta ctx "openai-responses-stream-records.eof" records
        eofRecords.size with
    | some record =>
        expect ctx "openai-responses-stream-records.eof.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-stream-records.eof.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-stream-records.eof.record_outcome_truncated"
          (record.observation.outcome == .truncated)
        expect ctx "openai-responses-stream-records.eof.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-responses-stream-records.eof.delivery_failed"
          (record.delivery == .failed)
        expectRecordPayloadFreeResponses ctx "openai-responses-stream-records.eof" record
    | none => pure ()
    setScenario ctx "openai-responses-status-400"
    let precommitBefore ← snapshotProviders ctx
    let precommitRecords ← records.get
    let precommitResponse ← exchangeParsedAtPort ctx
      "openai-responses-stream-records.precommit" port
      (rawOpenAIResponsesRequestAtPort ctx port streamBody) 3000
    assertOpenAIResponsesStreamError ctx "openai-responses-stream-records.precommit"
      precommitResponse 400 "synthetic_openai_responses_code" "invalid_request_error"
      none
    expectDispatchedOpenAI ctx "openai-responses-stream-records.precommit" precommitBefore
    checkOpenAIResponsesStreamUpstreamRequest ctx
      "openai-responses-stream-records.precommit"
      (precommitBefore.upstreamRequests + 1) streamBody
    match ← expectLocalRecordDelta ctx "openai-responses-stream-records.precommit"
        records precommitRecords.size with
    | some record =>
        expect ctx "openai-responses-stream-records.precommit.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-stream-records.precommit.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-stream-records.precommit.record_outcome"
          (record.observation.outcome == .providerError (some 400) none)
        expect ctx "openai-responses-stream-records.precommit.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-responses-stream-records.precommit.delivery_pre_commit_error"
          (record.delivery == .preCommitError)
        expectRecordPayloadFreeResponses ctx
          "openai-responses-stream-records.precommit" record
        match firstId? with
        | some firstId =>
            expect ctx "openai-responses-stream-records.precommit.distinct_id"
              (record.exchangeId != firstId)
        | none => pure ()
    | none => pure ()
  withRouteServer ctx (← makeConfigWith ctx {
      maxInFlight := 1
      exchangeDeadlineMs := 5000
      streamLimits := { maxPendingEventBytes := 64, maxResponseBytes := some 1024 }
      onExchange := some observer }) fun _server port => do
    setScenario ctx "openai-responses-stream-limit-single"
    let limitBefore ← snapshotProviders ctx
    let limitRecords ← records.get
    let limitResponse ← sendStreamRawAtPort ctx port
      (rawOpenAIResponsesRequestAtPort ctx port streamBody)
    expect ctx "openai-responses-stream-records.limit.head_present"
      limitResponse.headPresent
    expectNat ctx "openai-responses-stream-records.limit.status" 200 limitResponse.status
    expect ctx "openai-responses-stream-records.limit.chunked"
      (containsSubstr limitResponse.transferEncoding "chunked")
    expect ctx "openai-responses-stream-records.limit.prefix_only"
      (limitResponse.decoded == validPrefix)
    expect ctx "openai-responses-stream-records.limit.no_terminal_chunk"
      (!limitResponse.terminalChunk)
    expect ctx "openai-responses-stream-records.limit.incomplete" (!limitResponse.complete)
    expectOpenAIProviderSecretAbsent ctx "openai-responses-stream-records.limit"
      limitResponse.decoded
    expectDispatchedOpenAI ctx "openai-responses-stream-records.limit" limitBefore
    checkOpenAIResponsesStreamUpstreamRequest ctx
      "openai-responses-stream-records.limit" (limitBefore.upstreamRequests + 1)
      streamBody
    match ← expectLocalRecordDelta ctx "openai-responses-stream-records.limit" records
        limitRecords.size with
    | some record =>
        let breach := Llm.Limits.LimitBreach.pendingEventBytes 65 64
        expect ctx "openai-responses-stream-records.limit.record_provider"
          (record.observation.provider == Llm.Deployment.ProviderId.openAI)
        expect ctx "openai-responses-stream-records.limit.record_operation"
          (record.observation.operation == .responses)
        expect ctx "openai-responses-stream-records.limit.record_model"
          (record.observation.observedModel == none)
        expect ctx "openai-responses-stream-records.limit.observation_limit_breach"
          (record.observation.outcome == .limitBreach breach)
        expect ctx "openai-responses-stream-records.limit.upstream_not_completed"
          (!record.upstreamCompleted)
        expect ctx "openai-responses-stream-records.limit.delivery_limit_breach"
          (record.delivery == Delivery.DeliveryOutcome.limitBreach breach)
        expectRecordPayloadFreeResponses ctx "openai-responses-stream-records.limit"
          record
    | none => pure ()
  expectNat ctx "openai-responses-stream-records.default_observer_untouched" 0
    ((← ctx.records.get).size - globalBefore.size)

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
  | "stream-parity" => scenarioStreamParity ctx
  | "stream-tool-fragments" => scenarioStreamToolFragments ctx
  | "stream-precommit-errors" => scenarioStreamPrecommitErrors ctx
  | "stream-sibling-isolation" => scenarioStreamSiblingIsolation ctx
  | "lane-capacity-ownership" => scenarioLaneCapacityOwnership ctx
  | "cross-lane-capacity" => scenarioCrossLaneCapacity ctx
  | "cancel-queued-data" => scenarioCancelQueuedData ctx
  | "stall-after-chunk" => scenarioStallAfterChunk ctx
  | "stall-waiting-headers" => scenarioStallWaitingHeaders ctx
  | "stall-downstream-writes" => scenarioStallDownstreamWrites ctx
  | "stall-cancelled" => scenarioStallCancelled ctx
  | "bounded-shutdown" => scenarioBoundedShutdown ctx
  | "bounded-shutdown-report" => scenarioBoundedShutdownReport ctx
  | "bounded-shutdown-incomplete" => scenarioBoundedShutdownIncomplete ctx
  | "shutdown-data-capacity" => scenarioShutdownDataCapacity ctx
  | "stream-late-claim" => scenarioStreamLateClaim ctx
  | "stream-pending-limit" => scenarioStreamPendingLimit ctx
  | "stream-observation-pending-limit" => scenarioStreamObservationPendingLimit ctx
  | "stream-observation-eof-unverified" => scenarioStreamObservationEofUnverified ctx
  | "stream-response-bound" => scenarioStreamResponseBound ctx
  | "stream-early-close" => scenarioStreamEarlyClose ctx
  | "stream-delivery-distinction" => scenarioStreamDeliveryDistinction ctx
  | "stream-deadline-races" => scenarioStreamDeadlineRaces ctx
  | "owner-expiry" => scenarioOwnerExpiry ctx
  | "finite-record-success" => scenarioFiniteRecordSuccess ctx
  | "finite-record-provider-error" => scenarioFiniteRecordProviderError ctx
  | "finite-record-timeout" => scenarioFiniteRecordTimeout ctx
  | "finite-record-no-dispatch" => scenarioFiniteRecordNoDispatch ctx
  | "finite-record-mixed" => scenarioFiniteRecordMixed ctx
  | "openai-route" => scenarioOpenAIRoute ctx
  | "openai-auth" => scenarioOpenAIAuth ctx
  | "openai-admission" => scenarioOpenAIAdmission ctx
  | "openai-deployment" => scenarioOpenAIDeployment ctx
  | "openai-credential" => scenarioOpenAICredential ctx
  | "openai-finite-success" => scenarioOpenAIFiniteSuccess ctx
  | "openai-upstream-error" =>
      scenarioOpenAIUpstreamError ctx "openai-upstream-error" "openai-provider-error"
        502 "upstream_failed" "server_error"
  | "openai-upstream-status-400" =>
      scenarioOpenAIUpstreamError ctx "openai-upstream-status-400" "openai-status-400"
        400 "synthetic_openai_code" "invalid_request_error"
  | "openai-upstream-status-422" =>
      scenarioOpenAIUpstreamError ctx "openai-upstream-status-422" "openai-status-422"
        422 "synthetic_openai_code" "invalid_request_error"
  | "openai-upstream-status-429" =>
      scenarioOpenAIUpstreamError ctx "openai-upstream-status-429" "openai-status-429"
        429 "synthetic_openai_code" "invalid_request_error"
  | "openai-upstream-status-422-type-only" =>
      scenarioOpenAIUpstreamError ctx "openai-upstream-status-422-type-only"
        "openai-status-422-type-only" 422 "synthetic_openai_type" "invalid_request_error"
  | "openai-upstream-status-400-unsafe-code" =>
      scenarioOpenAIUpstreamError ctx "openai-upstream-status-400-unsafe-code"
        "openai-status-400-unsafe-code" 400 "upstream_error" "invalid_request_error"
  | "openai-upstream-status-401" =>
      scenarioOpenAIUpstreamError ctx "openai-upstream-status-401" "openai-status-401"
        502 "upstream_credential_failed" "server_error"
  | "openai-upstream-status-403" =>
      scenarioOpenAIUpstreamError ctx "openai-upstream-status-403" "openai-status-403"
        502 "upstream_credential_failed" "server_error"
  | "openai-upstream-status-500" =>
      scenarioOpenAIUpstreamError ctx "openai-upstream-status-500" "openai-status-500"
        500 "synthetic_openai_code" "server_error"
  | "openai-upstream-status-500-long-code" =>
      scenarioOpenAIUpstreamError ctx "openai-upstream-status-500-long-code"
        "openai-status-500-long-code" 500 "upstream_error" "server_error"
  | "openai-upstream-status-503" =>
      scenarioOpenAIUpstreamError ctx "openai-upstream-status-503" "openai-status-503"
        503 "synthetic_openai_code" "server_error"
  | "openai-upstream-status-429-retry" =>
      scenarioOpenAIUpstreamErrorWithHeaders ctx "openai-upstream-status-429-retry"
        "openai-status-429-retry" 429 "synthetic_openai_code" "invalid_request_error"
        (some "synthetic-openai-request-id-429") (some "120")
  | "openai-upstream-status-503-retry-date" =>
      scenarioOpenAIUpstreamErrorWithHeaders ctx "openai-upstream-status-503-retry-date"
        "openai-status-503-retry-date" 503 "synthetic_openai_code" "server_error"
        (some "synthetic-openai-request-id-503")
        (some "Wed, 21 Oct 2026 07:28:00 GMT")
  | "openai-upstream-status-429-retry-invalid" =>
      scenarioOpenAIUpstreamError ctx "openai-upstream-status-429-retry-invalid"
        "openai-status-429-retry-invalid" 429 "synthetic_openai_code" "invalid_request_error"
  | "openai-upstream-status-429-retry-oversized" =>
      scenarioOpenAIUpstreamError ctx "openai-upstream-status-429-retry-oversized"
        "openai-status-429-retry-oversized" 429 "synthetic_openai_code"
        "invalid_request_error"
  | "openai-upstream-status-500-retry" =>
      scenarioOpenAIUpstreamError ctx "openai-upstream-status-500-retry"
        "openai-status-500-retry" 500 "synthetic_openai_code" "server_error"
  | "openai-upstream-malformed" => scenarioOpenAIUpstreamMalformed ctx

  | "openai-stream-parity" => scenarioOpenAIStreamParity ctx
  | "openai-stream-tool-usage" => scenarioOpenAIStreamToolUsage ctx
  | "openai-stream-no-completion" => scenarioOpenAIStreamNoCompletion ctx
  | "openai-stream-pending-limit" => scenarioOpenAIStreamPendingLimit ctx
  | "openai-stream-observation-truncated" =>
      scenarioOpenAIStreamObservationTruncated ctx
  | "openai-stream-precommit-errors" => scenarioOpenAIStreamPrecommitErrors ctx
  | "openai-unimplemented-targets" => scenarioOpenAIUnimplementedTargets ctx
  | "openai-deadline" => scenarioOpenAIDeadline ctx
  | "openai-capacity" => scenarioOpenAICapacity ctx
  | "openai-handoff" => scenarioOpenAIHandoff ctx
  | "openai-stream-late-claim" => scenarioOpenAIStreamLateClaim ctx
  | "openai-stream-early-close" => scenarioOpenAIStreamEarlyClose ctx
  | "openai-stream-sibling" => scenarioOpenAIStreamSibling ctx
  | "openai-shutdown" => scenarioOpenAIBoundedShutdown ctx
  | "openai-shutdown-incomplete" => scenarioOpenAIBoundedShutdownIncomplete ctx
  | "openai-finite-records" => scenarioOpenAIFiniteRecords ctx
  | "openai-stream-records" => scenarioOpenAIStreamRecords ctx
  | "openai-responses-route" => scenarioOpenAIResponsesRoute ctx
  | "openai-responses-auth" => scenarioOpenAIResponsesAuth ctx
  | "openai-responses-admission" => scenarioOpenAIResponsesAdmission ctx
  | "openai-responses-deployment" => scenarioOpenAIResponsesDeployment ctx
  | "openai-responses-credential" => scenarioOpenAIResponsesCredential ctx
  | "openai-responses-finite-success" => scenarioOpenAIResponsesFiniteSuccess ctx
  | "openai-responses-upstream-error" =>
      scenarioOpenAIResponsesUpstreamError ctx "openai-responses-upstream-error"
        "openai-responses-provider-error" 502 "upstream_failed" "server_error"
  | "openai-responses-upstream-status-400" =>
      scenarioOpenAIResponsesUpstreamError ctx "openai-responses-upstream-status-400"
        "openai-responses-status-400" 400 "synthetic_openai_responses_code"
        "invalid_request_error"
  | "openai-responses-upstream-status-422" =>
      scenarioOpenAIResponsesUpstreamError ctx "openai-responses-upstream-status-422"
        "openai-responses-status-422" 422 "synthetic_openai_responses_code"
        "invalid_request_error"
  | "openai-responses-upstream-status-429" =>
      scenarioOpenAIResponsesUpstreamError ctx "openai-responses-upstream-status-429"
        "openai-responses-status-429" 429 "synthetic_openai_responses_code"
        "invalid_request_error"
  | "openai-responses-upstream-status-422-type-only" =>
      scenarioOpenAIResponsesUpstreamError ctx
        "openai-responses-upstream-status-422-type-only"
        "openai-responses-status-422-type-only" 422 "synthetic_openai_responses_type"
        "invalid_request_error"
  | "openai-responses-upstream-status-400-unsafe-code" =>
      scenarioOpenAIResponsesUpstreamError ctx
        "openai-responses-upstream-status-400-unsafe-code"
        "openai-responses-status-400-unsafe-code" 400 "upstream_error"
        "invalid_request_error"
  | "openai-responses-upstream-status-401" =>
      scenarioOpenAIResponsesUpstreamError ctx "openai-responses-upstream-status-401"
        "openai-responses-status-401" 502 "upstream_credential_failed" "server_error"
  | "openai-responses-upstream-status-403" =>
      scenarioOpenAIResponsesUpstreamError ctx "openai-responses-upstream-status-403"
        "openai-responses-status-403" 502 "upstream_credential_failed" "server_error"
  | "openai-responses-upstream-status-500" =>
      scenarioOpenAIResponsesUpstreamError ctx "openai-responses-upstream-status-500"
        "openai-responses-status-500" 500 "synthetic_openai_responses_code"
        "server_error"
  | "openai-responses-upstream-status-500-long-code" =>
      scenarioOpenAIResponsesUpstreamError ctx
        "openai-responses-upstream-status-500-long-code"
        "openai-responses-status-500-long-code" 500 "upstream_error" "server_error"
  | "openai-responses-upstream-status-503" =>
      scenarioOpenAIResponsesUpstreamError ctx "openai-responses-upstream-status-503"
        "openai-responses-status-503" 503 "synthetic_openai_responses_code"
        "server_error"
  | "openai-responses-upstream-status-429-retry" =>
      scenarioOpenAIResponsesUpstreamErrorWithHeaders ctx
        "openai-responses-upstream-status-429-retry"
        "openai-responses-status-429-retry" 429 "synthetic_openai_responses_code"
        "invalid_request_error" (some "synthetic-responses-request-id-429")
        (some "120")
  | "openai-responses-upstream-status-503-retry-date" =>
      scenarioOpenAIResponsesUpstreamErrorWithHeaders ctx
        "openai-responses-upstream-status-503-retry-date"
        "openai-responses-status-503-retry-date" 503 "synthetic_openai_responses_code"
        "server_error" (some "synthetic-responses-request-id-503")
        (some "Wed, 21 Oct 2026 07:28:00 GMT")
  | "openai-responses-upstream-status-429-retry-invalid" =>
      scenarioOpenAIResponsesUpstreamError ctx
        "openai-responses-upstream-status-429-retry-invalid"
        "openai-responses-status-429-retry-invalid" 429
        "synthetic_openai_responses_code" "invalid_request_error"
  | "openai-responses-upstream-status-429-retry-oversized" =>
      scenarioOpenAIResponsesUpstreamError ctx
        "openai-responses-upstream-status-429-retry-oversized"
        "openai-responses-status-429-retry-oversized" 429
        "synthetic_openai_responses_code" "invalid_request_error"
  | "openai-responses-upstream-status-500-retry" =>
      scenarioOpenAIResponsesUpstreamError ctx
        "openai-responses-upstream-status-500-retry"
        "openai-responses-status-500-retry" 500 "synthetic_openai_responses_code"
        "server_error"
  | "openai-responses-upstream-malformed" => scenarioOpenAIResponsesUpstreamMalformed ctx
  | "openai-responses-stream-parity" => scenarioOpenAIResponsesStreamParity ctx
  | "openai-responses-stream-tool-usage" => scenarioOpenAIResponsesStreamToolUsage ctx
  | "openai-responses-stream-error" => scenarioOpenAIResponsesStreamError ctx
  | "openai-responses-stream-failed" => scenarioOpenAIResponsesStreamFailed ctx
  | "openai-responses-stream-incomplete" => scenarioOpenAIResponsesStreamIncomplete ctx
  | "openai-responses-stream-no-completion" =>
      scenarioOpenAIResponsesStreamNoCompletion ctx
  | "openai-responses-stream-pending-limit" =>
      scenarioOpenAIResponsesStreamPendingLimit ctx
  | "openai-responses-stream-observation-truncated" =>
      scenarioOpenAIResponsesStreamObservationTruncated ctx
  | "openai-responses-stream-precommit-errors" =>
      scenarioOpenAIResponsesStreamPrecommitErrors ctx
  | "openai-responses-deadline" => scenarioOpenAIResponsesDeadline ctx
  | "openai-responses-capacity" => scenarioOpenAIResponsesCapacity ctx
  | "openai-responses-handoff" => scenarioOpenAIResponsesHandoff ctx
  | "openai-responses-stream-late-claim" =>
      scenarioOpenAIResponsesStreamLateClaim ctx
  | "openai-responses-stream-early-close" =>
      scenarioOpenAIResponsesStreamEarlyClose ctx
  | "openai-responses-stream-sibling" => scenarioOpenAIResponsesStreamSibling ctx
  | "openai-responses-shutdown" => scenarioOpenAIResponsesBoundedShutdown ctx
  | "openai-responses-shutdown-incomplete" =>
      scenarioOpenAIResponsesBoundedShutdownIncomplete ctx
  | "openai-responses-finite-records" => scenarioOpenAIResponsesFiniteRecords ctx
  | "openai-responses-stream-records" => scenarioOpenAIResponsesStreamRecords ctx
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
  "capacity",
  "stream-parity", "stream-tool-fragments", "stream-precommit-errors",
  "stream-sibling-isolation", "lane-capacity-ownership", "cross-lane-capacity",
  "cancel-queued-data", "stall-after-chunk", "stall-waiting-headers",
  "stall-downstream-writes", "stall-cancelled", "stream-late-claim",
  "stream-pending-limit", "stream-observation-pending-limit",
  "stream-observation-eof-unverified", "stream-response-bound", "stream-early-close",
  "stream-delivery-distinction", "stream-deadline-races", "owner-expiry",
  "finite-record-success", "finite-record-provider-error", "finite-record-timeout",
  "finite-record-no-dispatch", "finite-record-mixed", "bounded-shutdown",
  "bounded-shutdown-report", "bounded-shutdown-incomplete", "shutdown-data-capacity",
  "openai-route", "openai-auth", "openai-admission", "openai-deployment",
  "openai-credential", "openai-finite-success", "openai-upstream-error",
  "openai-upstream-status-400", "openai-upstream-status-422",
  "openai-upstream-status-429", "openai-upstream-status-422-type-only",
  "openai-upstream-status-400-unsafe-code", "openai-upstream-status-401",
  "openai-upstream-status-403", "openai-upstream-status-500",
  "openai-upstream-status-500-long-code", "openai-upstream-status-503",
  "openai-upstream-status-429-retry", "openai-upstream-status-503-retry-date",
  "openai-upstream-status-429-retry-invalid", "openai-upstream-status-429-retry-oversized",
  "openai-upstream-status-500-retry", "openai-upstream-malformed",
  "openai-stream-parity", "openai-stream-tool-usage", "openai-stream-no-completion",
  "openai-stream-pending-limit", "openai-stream-observation-truncated",
  "openai-stream-precommit-errors",
  "openai-unimplemented-targets", "openai-deadline", "openai-capacity",
  "openai-handoff", "openai-stream-late-claim", "openai-stream-early-close",
  "openai-stream-sibling", "openai-shutdown", "openai-shutdown-incomplete",
  "openai-finite-records", "openai-stream-records",
  "openai-responses-route", "openai-responses-auth", "openai-responses-admission",
  "openai-responses-deployment", "openai-responses-credential",
  "openai-responses-finite-success", "openai-responses-upstream-error",
  "openai-responses-upstream-status-400", "openai-responses-upstream-status-422",
  "openai-responses-upstream-status-429",
  "openai-responses-upstream-status-422-type-only",
  "openai-responses-upstream-status-400-unsafe-code",
  "openai-responses-upstream-status-401", "openai-responses-upstream-status-403",
  "openai-responses-upstream-status-500",
  "openai-responses-upstream-status-500-long-code",
  "openai-responses-upstream-status-503",
  "openai-responses-upstream-status-429-retry",
  "openai-responses-upstream-status-503-retry-date",
  "openai-responses-upstream-status-429-retry-invalid",
  "openai-responses-upstream-status-429-retry-oversized",
  "openai-responses-upstream-status-500-retry",
  "openai-responses-upstream-malformed", "openai-responses-stream-parity",
  "openai-responses-stream-tool-usage", "openai-responses-stream-error",
  "openai-responses-stream-failed", "openai-responses-stream-incomplete",
  "openai-responses-stream-no-completion",
  "openai-responses-stream-pending-limit",
  "openai-responses-stream-observation-truncated",
  "openai-responses-stream-precommit-errors", "openai-responses-deadline",
  "openai-responses-capacity", "openai-responses-handoff",
  "openai-responses-stream-late-claim", "openai-responses-stream-early-close",
  "openai-responses-stream-sibling", "openai-responses-shutdown",
  "openai-responses-shutdown-incomplete", "openai-responses-finite-records",
  "openai-responses-stream-records"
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
  | "streaming" => ["stream-parity", "stream-tool-fragments", "stream-precommit-errors",
      "stream-sibling-isolation", "stream-late-claim", "stream-pending-limit",
      "stream-observation-pending-limit", "stream-observation-eof-unverified",
      "stream-response-bound", "stream-early-close", "stream-delivery-distinction",
      "stream-deadline-races", "owner-expiry"]
  | "runtime" => ["lane-capacity-ownership", "cross-lane-capacity", "cancel-queued-data",
      "stall-after-chunk", "stall-waiting-headers", "stall-downstream-writes",
      "stall-cancelled", "bounded-shutdown", "bounded-shutdown-report",
      "bounded-shutdown-incomplete", "shutdown-data-capacity"]
  | "finite" => ["finite-record-success", "finite-record-provider-error",
      "finite-record-timeout", "finite-record-no-dispatch", "finite-record-mixed"]
  | "openai-streaming" => ["openai-stream-parity", "openai-stream-tool-usage",
      "openai-stream-no-completion", "openai-stream-pending-limit",
      "openai-stream-observation-truncated", "openai-stream-precommit-errors"]
  | "openai-runtime" => ["openai-unimplemented-targets", "openai-deadline",
      "openai-capacity", "openai-handoff", "openai-stream-late-claim",
      "openai-stream-early-close", "openai-stream-sibling", "openai-shutdown",
      "openai-shutdown-incomplete", "openai-finite-records",
      "openai-stream-records"]
  | "openai" => ["openai-route", "openai-auth", "openai-admission", "openai-deployment",
      "openai-credential", "openai-finite-success", "openai-upstream-error",
      "openai-upstream-status-400", "openai-upstream-status-422",
      "openai-upstream-status-429", "openai-upstream-status-422-type-only",
      "openai-upstream-status-400-unsafe-code", "openai-upstream-status-401",
      "openai-upstream-status-403", "openai-upstream-status-500",
      "openai-upstream-status-500-long-code", "openai-upstream-status-503",
      "openai-upstream-status-429-retry", "openai-upstream-status-503-retry-date",
      "openai-upstream-status-429-retry-invalid", "openai-upstream-status-429-retry-oversized",
      "openai-upstream-status-500-retry", "openai-upstream-malformed",
      "openai-stream-parity", "openai-stream-tool-usage", "openai-stream-no-completion",
      "openai-stream-pending-limit", "openai-stream-observation-truncated",
      "openai-stream-precommit-errors", "openai-unimplemented-targets", "openai-deadline",
      "openai-capacity", "openai-handoff", "openai-stream-late-claim",
      "openai-stream-early-close", "openai-stream-sibling", "openai-shutdown",
      "openai-shutdown-incomplete", "openai-finite-records", "openai-stream-records"]
  | "openai-responses-streaming" =>
      ["openai-responses-stream-parity", "openai-responses-stream-tool-usage",
       "openai-responses-stream-error", "openai-responses-stream-failed",
       "openai-responses-stream-incomplete", "openai-responses-stream-no-completion",
       "openai-responses-stream-pending-limit",
       "openai-responses-stream-observation-truncated",
       "openai-responses-stream-precommit-errors"]
  | "openai-responses-runtime" =>
      ["openai-responses-deadline", "openai-responses-capacity",
       "openai-responses-handoff", "openai-responses-stream-late-claim",
       "openai-responses-stream-early-close", "openai-responses-stream-sibling",
       "openai-responses-shutdown", "openai-responses-shutdown-incomplete",
       "openai-responses-finite-records", "openai-responses-stream-records"]
  | "openai-responses" =>
      ["openai-responses-route", "openai-responses-auth",
       "openai-responses-admission", "openai-responses-deployment",
       "openai-responses-credential", "openai-responses-finite-success",
       "openai-responses-upstream-error", "openai-responses-upstream-status-400",
       "openai-responses-upstream-status-422", "openai-responses-upstream-status-429",
       "openai-responses-upstream-status-422-type-only",
       "openai-responses-upstream-status-400-unsafe-code",
       "openai-responses-upstream-status-401",
       "openai-responses-upstream-status-403",
       "openai-responses-upstream-status-500",
       "openai-responses-upstream-status-500-long-code",
       "openai-responses-upstream-status-503",
       "openai-responses-upstream-status-429-retry",
       "openai-responses-upstream-status-503-retry-date",
       "openai-responses-upstream-status-429-retry-invalid",
       "openai-responses-upstream-status-429-retry-oversized",
       "openai-responses-upstream-status-500-retry",
       "openai-responses-upstream-malformed", "openai-responses-stream-parity",
       "openai-responses-stream-tool-usage", "openai-responses-stream-error",
       "openai-responses-stream-failed", "openai-responses-stream-incomplete",
       "openai-responses-stream-no-completion",
       "openai-responses-stream-pending-limit",
       "openai-responses-stream-observation-truncated",
       "openai-responses-stream-precommit-errors", "openai-responses-deadline",
       "openai-responses-capacity", "openai-responses-handoff",
       "openai-responses-stream-late-claim", "openai-responses-stream-early-close",
       "openai-responses-stream-sibling", "openai-responses-shutdown",
       "openai-responses-shutdown-incomplete", "openai-responses-finite-records",
       "openai-responses-stream-records"]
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
          let openAILookups ← IO.mkRef (0 : Nat)
          let openAIStoreMode ← IO.mkRef "ok"
          let failures ← IO.mkRef (#[] : Array String)
          let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
          let config ← makeConfig {
            port := 0
            stubPort := stubPort
            caFile := caFile
            fixturesDir := fixturesDir
            syncDir := syncDir
            lookups := lookups
            storeMode := storeMode
            openAILookups := openAILookups
            openAIStoreMode := openAIStoreMode
            failures := failures
            records := records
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
            openAILookups := openAILookups
            openAIStoreMode := openAIStoreMode
            failures := failures
            records := records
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
