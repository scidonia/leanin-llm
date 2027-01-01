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

private def removeIfExists (path : String) : IO Unit := do
  if ← System.FilePath.pathExists path then
    try IO.FS.removeFile path catch _ => pure ()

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
    (fixtureBytes : ByteArray) (expectedAccept : String := "application/json") : IO Unit := do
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

private structure ConfigArgs where
  readDeadlineMs : Nat := 30000
  exchangeDeadlineMs : Nat := 1500
  maxInFlight : Nat := 1
  maxResponseBytes : Nat := maxResponseBytes
  handoffDeadlineMs : Nat := 5000
  maxPendingHandoffs : Nat := 4
  streamLimits : Llm.Limits.StreamLimits := {}
  lifecycleHooks : Llm.Instrumentation.Hooks := Llm.Instrumentation.Hooks.noop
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
              (lifecycleHooks := args.lifecycleHooks) with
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
    let limitRecords := finalRecords.filter fun record =>
      match record.delivery with
      | .limitBreach (.pendingEventBytes _ _) => true
      | _ => false
    expectNat ctx "stream-pending-limit.limit_breach_records_retained" 2
      limitRecords.size

private def scenarioStreamResponseBound (ctx : CheckState) : IO Unit := do
  ctx.storeMode.set "ok"
  let bound : Nat := 588
  let fixture ← bodyFixture ctx "responses/stream_success.sse"
  let body ← bodyFixture ctx "stream_true.json"
  let controlOutcome :=
    let state := Llm.DeepSeek.observeChunk { maxResponseBytes := some 4 }
      Llm.DeepSeek.observeStart "data: x\n\n".toUTF8
    Llm.DeepSeek.classifyCleanEnd (Llm.DeepSeek.observeEnd state)
  expect ctx "stream-response-bound.breach_detector_control"
    (controlOutcome == .limitBreach (.responseBytes 5 4))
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
          let breach := Llm.Limits.LimitBreach.responseBytes (bound + 1) bound
          expect ctx (label ++ ".observation_response_breach")
            (record.observation.outcome == .limitBreach breach)
          expect ctx (label ++ ".delivery_delivered")
            (record.delivery == .delivered)
          expect ctx (label ++ ".upstream_not_completed")
            (!record.upstreamCompleted)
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
          expect ctx (label ++ ".bytes_not_truncated")
            (response.decoded == fixture)
      | [] => recordFailure ctx (label ++ ".record_missing")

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


/-! ## Lifecycle hook harness and scenarios -/

private inductive LifecycleEvent where
  | ingressStart (facts : Llm.Instrumentation.IngressFacts)
      (handle : Llm.Instrumentation.IngressHandle)
  | ingressEnd (handle : Llm.Instrumentation.IngressHandle)
      (facts : Llm.Instrumentation.IngressEndFacts)
  | attemptStart (facts : Llm.Instrumentation.AttemptFacts)
      (handle : Llm.Instrumentation.AttemptHandle)
  | attemptEnd (handle : Llm.Instrumentation.AttemptHandle)
      (observation : Llm.Lifecycle.Observation)
deriving Repr

private structure HookLog where
  events : Array String := #[]
  ordered : Array String := #[]
  orderedEvents : Array LifecycleEvent := #[]
  ingressStarts : Array
    (Llm.Instrumentation.IngressFacts × Llm.Instrumentation.IngressHandle) := #[]
  ingressEnds : Array
    (Llm.Instrumentation.IngressHandle × Llm.Instrumentation.IngressEndFacts) := #[]
  attemptStarts : Array
    (Llm.Instrumentation.AttemptFacts × Llm.Instrumentation.AttemptHandle) := #[]
  attemptEnds : Array
    (Llm.Instrumentation.AttemptHandle × Llm.Lifecycle.Observation) := #[]
  rendered : Array String := #[]

private structure HookRecorder where
  log : IO.Ref HookLog
  ingressCounter : IO.Ref USize
  attemptCounter : IO.Ref USize

private def newHookRecorder : IO HookRecorder := do
  let log ← IO.mkRef ({} : HookLog)
  let ingressCounter ← IO.mkRef (3000 : USize)
  let attemptCounter ← IO.mkRef (4000 : USize)
  pure { log := log, ingressCounter := ingressCounter, attemptCounter := attemptCounter }

private def recordingHooks (rec : HookRecorder) : Llm.Instrumentation.Hooks :=
  {
    ingressStart := fun facts => do
      rec.ingressCounter.modify (· + 1)
      let token ← rec.ingressCounter.get
      let handle := Llm.Instrumentation.IngressHandle.ofToken token
      let event := LifecycleEvent.ingressStart facts handle
      rec.log.modify fun state => { state with
        events := state.events.push "ingressStart"
        ordered := state.ordered.push (reprStr event)
        orderedEvents := state.orderedEvents.push event
        ingressStarts := state.ingressStarts.push (facts, handle)
        rendered := ((state.rendered.push (reprStr facts)).push (reprStr handle)) }
      pure handle
    ingressEnd := fun handle facts => do
      let event := LifecycleEvent.ingressEnd handle facts
      rec.log.modify fun state => { state with
        events := state.events.push "ingressEnd"
        ordered := state.ordered.push (reprStr event)
        orderedEvents := state.orderedEvents.push event
        ingressEnds := state.ingressEnds.push (handle, facts)
        rendered := ((state.rendered.push (reprStr handle)).push (reprStr facts)) }
    attemptStart := fun facts => do
      rec.attemptCounter.modify (· + 1)
      let token ← rec.attemptCounter.get
      let handle := Llm.Instrumentation.AttemptHandle.ofToken token
      let event := LifecycleEvent.attemptStart facts handle
      rec.log.modify fun state => { state with
        events := state.events.push "attemptStart"
        ordered := state.ordered.push (reprStr event)
        orderedEvents := state.orderedEvents.push event
        attemptStarts := state.attemptStarts.push (facts, handle)
        rendered := ((state.rendered.push (reprStr facts)).push (reprStr handle)) }
      pure handle
    attemptEnd := fun handle observation => do
      let event := LifecycleEvent.attemptEnd handle observation
      rec.log.modify fun state => { state with
        events := state.events.push "attemptEnd"
        ordered := state.ordered.push (reprStr event)
        orderedEvents := state.orderedEvents.push event
        attemptEnds := state.attemptEnds.push (handle, observation)
        rendered := ((state.rendered.push (reprStr handle)).push (reprStr observation)) }
  }

private structure ThrowFlags where
  ingressStart : Bool := false
  ingressEnd : Bool := false
  attemptStart : Bool := false
  attemptEnd : Bool := false

private abbrev secretGatewayIngressStartMarker : String :=
  "SECRET_GATEWAY_INGRESS_START_EXCEPTION"
private abbrev secretGatewayIngressEndMarker : String :=
  "SECRET_GATEWAY_INGRESS_END_EXCEPTION"
private abbrev secretGatewayAttemptStartMarker : String :=
  "SECRET_GATEWAY_ATTEMPT_START_EXCEPTION"
private abbrev secretGatewayAttemptEndMarker : String :=
  "SECRET_GATEWAY_ATTEMPT_END_EXCEPTION"

private def throwingHooks (rec : HookRecorder) (flags : ThrowFlags) :
    Llm.Instrumentation.Hooks :=
  let base := recordingHooks rec
  { base with
    ingressStart := fun facts => do
      let handle ← base.ingressStart facts
      if flags.ingressStart then
        throw (IO.userError secretGatewayIngressStartMarker)
      else
        pure handle
    ingressEnd := fun handle facts => do
      base.ingressEnd handle facts
      if flags.ingressEnd then
        throw (IO.userError secretGatewayIngressEndMarker)
      else
        pure ()
    attemptStart := fun facts => do
      let handle ← base.attemptStart facts
      if flags.attemptStart then
        throw (IO.userError secretGatewayAttemptStartMarker)
      else
        pure handle
    attemptEnd := fun handle observation => do
      base.attemptEnd handle observation
      if flags.attemptEnd then
        throw (IO.userError secretGatewayAttemptEndMarker)
      else
        pure () }

private def caughtErrorMessage? {α : Type} (act : IO α) : IO (Option String) := do
  try
    let _ ← act
    pure none
  catch error =>
    match error with
    | .userError message => pure (some message)
    | other => pure (some (toString other))

private def defaultAttemptFacts : Llm.Instrumentation.AttemptFacts := {
  provider := Llm.Deployment.ProviderId.deepSeek
  operation := .chatCompletions
  mode := .finite
  usageRole := .owner
  deploymentId := none
  parent := none }

private def syntheticAttemptObservation : Llm.Lifecycle.Observation := {
  provider := Llm.Deployment.ProviderId.deepSeek
  operation := .chatCompletions
  requestedModel := "deepseek-chat"
  deploymentId := some "deepseek-chat-main"
  observedModel := some "deepseek-chat"
  usageRole := .owner
  outcome := .success
  usage := {
    availability := .complete
    input := .known 13
    output := .known 6
    totalReported := .known 19 }
  cost := none
  sseEvents := 0
  trailingUsage := false
  responseBytes := 0 }

private def listGet? {α : Type} (xs : Array α) (index : Nat) : Option α :=
  xs.toList[index]?

private def ingressStartAt (log : HookLog) (index : Nat) :
    Llm.Instrumentation.IngressFacts × Llm.Instrumentation.IngressHandle :=
  match listGet? log.ingressStarts index with
  | some entry => entry
  | none => ({ surface := .gateway }, Llm.Instrumentation.IngressHandle.none)

private def ingressEndAt (log : HookLog) (index : Nat) :
    Llm.Instrumentation.IngressHandle × Llm.Instrumentation.IngressEndFacts :=
  match listGet? log.ingressEnds index with
  | some entry => entry
  | none => (Llm.Instrumentation.IngressHandle.none,
      ({ outcome := .completed, mode := none } : Llm.Instrumentation.IngressEndFacts))

private def attemptStartAt (log : HookLog) (index : Nat) :
    Llm.Instrumentation.AttemptFacts × Llm.Instrumentation.AttemptHandle :=
  match listGet? log.attemptStarts index with
  | some entry => entry
  | none => (defaultAttemptFacts, Llm.Instrumentation.AttemptHandle.none)

private def attemptEndAt (log : HookLog) (index : Nat) :
    Llm.Instrumentation.AttemptHandle × Llm.Lifecycle.Observation :=
  match listGet? log.attemptEnds index with
  | some entry => entry
  | none => (Llm.Instrumentation.AttemptHandle.none, syntheticAttemptObservation)

private def countInList {α : Type} [DecidableEq α] (xs : List α) (target : α) : Nat :=
  xs.foldl (fun count x => if x = target then count + 1 else count) 0

private def optionTokensDistinct (tokens : List (Option USize)) : Bool :=
  tokens.all (fun token => token.isSome) &&
    (let values := tokens.filterMap id
     values.all (fun token => countInList values token == 1))

private def listBijection {α : Type} [DecidableEq α] (starts ends : List α) : Bool :=
  starts.all (fun start => countInList ends start == 1) &&
    ends.all (fun finish => countInList starts finish == 1)

private def ingressTokenPresent (handle : Llm.Instrumentation.IngressHandle) : Bool :=
  (Llm.Instrumentation.IngressHandle.token? handle).isSome

private def attemptTokenPresent (handle : Llm.Instrumentation.AttemptHandle) : Bool :=
  (Llm.Instrumentation.AttemptHandle.token? handle).isSome

private def findEventIndexAux (predicate : LifecycleEvent → Bool) :
    Nat → List LifecycleEvent → Option Nat
  | _, [] => none
  | index, event :: rest =>
      if predicate event then some index
      else findEventIndexAux predicate (index + 1) rest

private def findEventIndex (events : List LifecycleEvent)
    (predicate : LifecycleEvent → Bool) : Option Nat :=
  findEventIndexAux predicate 0 events

private def ingressStartIndex? (log : HookLog)
    (handle : Llm.Instrumentation.IngressHandle) : Option Nat :=
  findEventIndex log.orderedEvents.toList fun event =>
    match event with
    | .ingressStart _ h => h == handle
    | _ => false

private def ingressEndIndex? (log : HookLog)
    (handle : Llm.Instrumentation.IngressHandle) : Option Nat :=
  findEventIndex log.orderedEvents.toList fun event =>
    match event with
    | .ingressEnd h _ => h == handle
    | _ => false

private def attemptStartIndex? (log : HookLog)
    (handle : Llm.Instrumentation.AttemptHandle) : Option Nat :=
  findEventIndex log.orderedEvents.toList fun event =>
    match event with
    | .attemptStart _ h => h == handle
    | _ => false

private def attemptStartIndexByParent? (log : HookLog)
    (parent : Llm.Instrumentation.IngressHandle) : Option Nat :=
  findEventIndex log.orderedEvents.toList fun event =>
    match event with
    | .attemptStart facts _ => facts.parent == some parent
    | _ => false

private def attemptStartEntryByParent? (log : HookLog)
    (parent : Llm.Instrumentation.IngressHandle) :
    Option (Llm.Instrumentation.AttemptFacts × Llm.Instrumentation.AttemptHandle) :=
  log.attemptStarts.toList.find? fun entry => entry.1.parent == some parent

private def attemptEndIndex? (log : HookLog)
    (handle : Llm.Instrumentation.AttemptHandle) : Option Nat :=
  findEventIndex log.orderedEvents.toList fun event =>
    match event with
    | .attemptEnd h _ => h == handle
    | _ => false

private def chainOrdered (first second third fourth : Option Nat) : Bool :=
  match first, second, third, fourth with
  | some a, some b, some c, some d => a < b && b < c && c < d
  | _, _, _, _ => false

private def hookRendered (log : HookLog) : String :=
  String.intercalate "\n" (log.ordered.toList ++ log.rendered.toList)

private def headersText (response : ParsedResponse) : String :=
  String.intercalate "\n" (response.headers.map fun (name, value) => name ++ ": " ++ value)

private def sendRawAtPort (ctx : CheckState) (port : Nat) (request : ByteArray) :
    IO ParsedResponse := do
  match ← tcpExchangeRaw port request with
  | .ok bytes => pure (parseResponse bytes)
  | .error detail => do
      recordFailure ctx s!"request_transport_error: {detail}"
      pure {}

private def eventSliceEquals (log : HookLog) (startIndex : Nat)
    (expected : List String) : Bool :=
  log.events.toList.drop startIndex == expected

private def expectEventSlice (ctx : CheckState) (label : String) (log : HookLog)
    (startIndex : Nat) (expected : List String) : IO Unit := do
  expect ctx (label ++ ".event_slice")
    (eventSliceEquals log startIndex expected)

private def expectIngressEnd (ctx : CheckState) (label : String)
    (actual : Llm.Instrumentation.IngressEndFacts)
    (outcome : Llm.Instrumentation.IngressOutcome)
    (mode : Option Llm.Deployment.Mode) : IO Unit := do
  expect ctx (label ++ ".outcome_exact") (actual.outcome == outcome)
  expect ctx (label ++ ".mode_exact") (actual.mode == mode)
  expect ctx (label ++ ".facts_exact")
    (actual == ({ outcome := outcome, mode := mode } :
      Llm.Instrumentation.IngressEndFacts))

private def expectAttemptFactsFields (ctx : CheckState) (label : String)
    (facts : Llm.Instrumentation.AttemptFacts) : IO Unit := do
  expect ctx (label ++ ".provider") (facts.provider == Llm.Deployment.ProviderId.deepSeek)
  expect ctx (label ++ ".operation") (facts.operation == .chatCompletions)
  expect ctx (label ++ ".mode_finite") (facts.mode == .finite)
  expect ctx (label ++ ".usage_role_owner") (facts.usageRole == .owner)
  expect ctx (label ++ ".deployment_id")
    (facts.deploymentId == some "deepseek-chat-main")

private def expectAttemptFacts (ctx : CheckState) (label : String)
    (facts : Llm.Instrumentation.AttemptFacts)
    (expectedParent : Option Llm.Instrumentation.IngressHandle) : IO Unit := do
  expectAttemptFactsFields ctx label facts
  expect ctx (label ++ ".parent") (facts.parent == expectedParent)

private def expectSuccessObservation (ctx : CheckState) (label : String)
    (observation : Llm.Lifecycle.Observation) (successBody : ByteArray) : IO Unit := do
  expect ctx (label ++ ".outcome_success") (observation.outcome == .success)
  expect ctx (label ++ ".provider")
    (observation.provider == Llm.Deployment.ProviderId.deepSeek)
  expect ctx (label ++ ".operation") (observation.operation == .chatCompletions)
  expectEq ctx (label ++ ".requested_model") "deepseek-chat"
    observation.requestedModel
  expect ctx (label ++ ".deployment_id")
    (observation.deploymentId == some "deepseek-chat-main")
  expect ctx (label ++ ".observed_model")
    (observation.observedModel == some "deepseek-chat")
  expect ctx (label ++ ".usage_role") (observation.usageRole == .owner)
  expect ctx (label ++ ".usage_availability")
    (observation.usage.availability == .complete)
  expect ctx (label ++ ".usage_input") (observation.usage.input == .known 13)
  expect ctx (label ++ ".usage_output") (observation.usage.output == .known 6)
  expect ctx (label ++ ".usage_total_reported")
    (observation.usage.totalReported == .known 19)
  expectNat ctx (label ++ ".sse_events") 0 observation.sseEvents
  expectNat ctx (label ++ ".response_bytes") successBody.size observation.responseBytes

private def expectSameResponse (ctx : CheckState) (label : String)
    (actual reference : ParsedResponse) : IO Unit := do
  expectNat ctx (label ++ ".status_equal") reference.status actual.status
  expect ctx (label ++ ".headers_equal") (actual.headers == reference.headers)
  expect ctx (label ++ ".body_equal") (actual.body == reference.body)

private def exceptionMarkers : List String :=
  [secretGatewayIngressStartMarker, secretGatewayIngressEndMarker,
   secretGatewayAttemptStartMarker, secretGatewayAttemptEndMarker]

private def expectExceptionMarkersAbsent (ctx : CheckState) (label : String)
    (text : String) : IO Unit := do
  for marker in exceptionMarkers do
    expect ctx (label ++ ".marker_absent." ++ marker) (!containsSubstr text marker)

private def withConfig (ctx : CheckState) (config : GatewayConfig)
    (action : Nat → IO Unit) : IO Unit := do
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

private def makeDefaultLifecycleConfig (ctx : CheckState) : IO GatewayConfig := do
  let args : ConfigArgs := {}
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
              (onExchange := onExchange) with
          | .ok config => pure config
          | .error error => throw (IO.userError s!"gateway config refused: {reprStr error}")

private structure RefusalRow where
  label : String
  request : ByteArray
  status : Nat
  code : String := ""
  errorType : String := ""
  param : Option String := none
  handlerLevel : Bool := true

private def scenarioRecordRefusals (ctx : CheckState) : IO Unit := do
  emit "lifecycle" "record-refusals"
  ctx.storeMode.set "ok"
  setScenario ctx "success"
  let rec ← newHookRecorder
  withRoute ctx { lifecycleHooks := recordingHooks rec } fun port => do
    let validBody ← bodyFixture ctx "success_chat.json"
    let validHeaders := defaultHeadersAtPort port validBody
    let tooLargeBody := limitBody (maxBodyBytes + 1)
    let tooLargeHeaders := defaultHeadersAtPort port tooLargeBody
    let invalidBody ← bodyFixture ctx "invalid_json.json"
    let privilegedBody ← bodyFixture ctx "privileged_mode.json"
    let postAt : List (String × String) → ByteArray → ByteArray :=
      fun headers body => buildRequest "POST" chatCompletionsPath "HTTP/1.1" headers body
    let trailerPayload ← bodyFixture ctx "success_chat.json"
    let trailerHeaders :=
      removeHeader (defaultHeadersAtPort port trailerPayload) "Content-Length"
    let trailerHeaders := replaceHeader trailerHeaders "Transfer-Encoding" "chunked"
    let trailerHeadLines := ("POST " ++ chatCompletionsPath ++ " HTTP/1.1") ::
      (trailerHeaders.map fun (name, value) => name ++ ": " ++ value)
    let trailerBody :=
      (natToHex trailerPayload.size ++ "\r\n").toUTF8 ++ trailerPayload ++ "\r\n".toUTF8 ++
        "0\r\nX-Synthetic-Trailer: inert\r\n\r\n".toUTF8
    let trailerRequest :=
      (String.intercalate "\r\n" trailerHeadLines ++ "\r\n\r\n").toUTF8 ++ trailerBody
    let rows : List RefusalRow := [
      { label := "route-method",
        request := buildRequest "GET" chatCompletionsPath "HTTP/1.1" validHeaders validBody,
        status := 405, code := "method_not_allowed",
        errorType := "invalid_request_error", param := none },
      { label := "route-target",
        request := buildRequest "POST" "/deepseek/v1/chat/completions?api-version=1"
          "HTTP/1.1" validHeaders validBody,
        status := 404, code := "route_not_found",
        errorType := "invalid_request_error", param := none },
      { label := "auth-missing",
        request := postAt (removeHeader validHeaders "Authorization") validBody,
        status := 401, code := "unauthorized",
        errorType := "authentication_error", param := none },
      { label := "body-trailers",
        request := trailerRequest,
        status := 400, code := "invalid_request",
        errorType := "invalid_request_error", param := some "trailer" },
      { label := "admission",
        request := postAt (defaultHeadersAtPort port invalidBody) invalidBody,
        status := 400, code := "invalid_json",
        errorType := "invalid_request_error", param := none },
      { label := "admission-privileged",
        request := postAt (defaultHeadersAtPort port privilegedBody) privilegedBody,
        status := 400, code := "unsupported_mode",
        errorType := "invalid_request_error", param := some "web_search" },
      { label := "body-limit-too-large",
        request := postAt tooLargeHeaders tooLargeBody,
        status := 413, handlerLevel := false }
    ]
    for row in rows do
      let label := s!"record-refusals.{row.label}"
      let before ← snapshot ctx
      let logBefore ← rec.log.get
      let response ← sendRawAtPort ctx port row.request
      if row.handlerLevel then do
        assertError ctx label response row.status row.code row.errorType row.param
        expectNoProvider ctx label before
        let logAfter ← rec.log.get
        expect ctx (label ++ ".event_order")
          (eventSliceEquals logAfter logBefore.events.size ["ingressStart", "ingressEnd"])
        expectNat ctx (label ++ ".ingress_start_delta")
          (logBefore.ingressStarts.size + 1) logAfter.ingressStarts.size
        expectNat ctx (label ++ ".ingress_end_delta")
          (logBefore.ingressEnds.size + 1) logAfter.ingressEnds.size
        expectNat ctx (label ++ ".attempt_start_delta")
          logBefore.attemptStarts.size logAfter.attemptStarts.size
        expectNat ctx (label ++ ".attempt_end_delta")
          logBefore.attemptEnds.size logAfter.attemptEnds.size
        let (startFacts, startHandle) :=
          ingressStartAt logAfter logBefore.ingressStarts.size
        let (endHandle, endFacts) :=
          ingressEndAt logAfter logBefore.ingressEnds.size
        expect ctx (label ++ ".surface_gateway") (startFacts.surface == .gateway)
        expect ctx (label ++ ".start_handle_present") (ingressTokenPresent startHandle)
        expect ctx (label ++ ".end_handle_equality") (endHandle == startHandle)
        expect ctx (label ++ ".end_handle_token")
          ((Llm.Instrumentation.IngressHandle.token? endHandle ==
            Llm.Instrumentation.IngressHandle.token? startHandle) &&
           ingressTokenPresent startHandle)
        expectIngressEnd ctx (label ++ ".end_facts") endFacts .refused none
      else do
        expectNat ctx (label ++ ".status") row.status response.status
        expectNoProvider ctx label before
        let logAfter ← rec.log.get
        expect ctx (label ++ ".no_events_appended")
          (logAfter.events.size == logBefore.events.size)
        expectNat ctx (label ++ ".ingress_start_delta")
          logBefore.ingressStarts.size logAfter.ingressStarts.size
        expectNat ctx (label ++ ".ingress_end_delta")
          logBefore.ingressEnds.size logAfter.ingressEnds.size
        expectNat ctx (label ++ ".attempt_start_delta")
          logBefore.attemptStarts.size logAfter.attemptStarts.size
        expectNat ctx (label ++ ".attempt_end_delta")
          logBefore.attemptEnds.size logAfter.attemptEnds.size
    let finalLog ← rec.log.get
    let rowCount := (rows.filter fun row => row.handlerLevel).length
    expectNat ctx "record-refusals.total_ingress_starts" rowCount
      finalLog.ingressStarts.size
    expectNat ctx "record-refusals.total_ingress_ends" rowCount
      finalLog.ingressEnds.size
    expectNat ctx "record-refusals.total_attempt_starts" 0 finalLog.attemptStarts.size
    expectNat ctx "record-refusals.total_attempt_ends" 0 finalLog.attemptEnds.size
    let startHandles := finalLog.ingressStarts.toList.map fun entry => entry.2
    let endHandles := finalLog.ingressEnds.toList.map fun entry => entry.1
    let startTokens := startHandles.map fun handle =>
      Llm.Instrumentation.IngressHandle.token? handle
    expect ctx "record-refusals.start_tokens_distinct"
      (optionTokensDistinct startTokens)
    expect ctx "record-refusals.end_start_bijection"
      (listBijection startHandles endHandles)
    expect ctx "record-refusals.no_end_without_start"
      (endHandles.all (fun handle =>
        (startHandles.filter fun start => start == handle).length == 1))
    IO.sleep 60
    let settled ← rec.log.get
    expect ctx "record-refusals.no_extra_events_after_settle"
      (settled.events.size == finalLog.events.size &&
       settled.ingressStarts.size == finalLog.ingressStarts.size &&
       settled.ingressEnds.size == finalLog.ingressEnds.size &&
       settled.attemptStarts.size == finalLog.attemptStarts.size &&
       settled.attemptEnds.size == finalLog.attemptEnds.size)
    let rendered := hookRendered finalLog
    expect ctx "record-refusals.control_gateway" (containsSubstr rendered "gateway")
    expect ctx "record-refusals.control_refused" (containsSubstr rendered "refused")
    expect ctx "record-refusals.control_none" (containsSubstr rendered "none")

private def scenarioRecordFinite (ctx : CheckState) : IO Unit := do
  emit "lifecycle" "record-finite"
  ctx.storeMode.set "ok"
  setScenario ctx "success"
  let rec ← newHookRecorder
  withRoute ctx { lifecycleHooks := recordingHooks rec } fun port => do
    let body ← bodyFixture ctx "success_chat.json"
    let successBody ← bodyFixture ctx "responses/success.json"
    let before ← snapshot ctx
    let response ← sendRawAtPort ctx port (rawRequestAtPort ctx port body)
    assertSuccess ctx "record-finite" response successBody
    expectDispatched ctx "record-finite" before
    checkUpstreamRequest ctx "record-finite" (before.2 + 1) body
    let log ← rec.log.get
    expect ctx "record-finite.events_order"
      (log.events.toList == ["ingressStart", "attemptStart", "attemptEnd", "ingressEnd"])
    expectNat ctx "record-finite.ingress_start_count" 1 log.ingressStarts.size
    expectNat ctx "record-finite.ingress_end_count" 1 log.ingressEnds.size
    expectNat ctx "record-finite.attempt_start_count" 1 log.attemptStarts.size
    expectNat ctx "record-finite.attempt_end_count" 1 log.attemptEnds.size
    expectNat ctx "record-finite.client_surface_ingress_count" 0
      (log.ingressStarts.toList.filter fun entry => entry.1.surface == .client).length
    let (istartFacts, istartHandle) := ingressStartAt log 0
    let (iendHandle, iendFacts) := ingressEndAt log 0
    let (astartFacts, astartHandle) := attemptStartAt log 0
    let (aendHandle, aendObs) := attemptEndAt log 0
    expect ctx "record-finite.ingress_surface" (istartFacts.surface == .gateway)
    expect ctx "record-finite.ingress_start_handle_present"
      (ingressTokenPresent istartHandle)
    expect ctx "record-finite.ingress_start_token_3001"
      (Llm.Instrumentation.IngressHandle.token? istartHandle == some (3001 : USize))
    expectAttemptFacts ctx "record-finite.attempt_start" astartFacts (some istartHandle)
    expect ctx "record-finite.attempt_handle_present"
      (attemptTokenPresent astartHandle)
    expect ctx "record-finite.attempt_start_token_4001"
      (Llm.Instrumentation.AttemptHandle.token? astartHandle == some (4001 : USize))
    expect ctx "record-finite.attempt_handle_distinct_from_ingress"
      (Llm.Instrumentation.AttemptHandle.token? astartHandle !=
        Llm.Instrumentation.IngressHandle.token? istartHandle)
    expect ctx "record-finite.attempt_end_handle_matches"
      (aendHandle == astartHandle)
    expectSuccessObservation ctx "record-finite.attempt_end_observation"
      aendObs successBody
    expect ctx "record-finite.ingress_end_handle_matches"
      (iendHandle == istartHandle)
    expect ctx "record-finite.ingress_end_handle_token"
      ((Llm.Instrumentation.IngressHandle.token? iendHandle ==
          Llm.Instrumentation.IngressHandle.token? istartHandle) &&
        ingressTokenPresent istartHandle)
    expectIngressEnd ctx "record-finite.ingress_end_facts"
      iendFacts .completed (some .finite)
    IO.sleep 60
    let settled ← rec.log.get
    expect ctx "record-finite.no_extra_events_after_settle"
      (settled.events.size == log.events.size &&
       settled.ingressStarts.size == 1 && settled.ingressEnds.size == 1 &&
       settled.attemptStarts.size == 1 && settled.attemptEnds.size == 1)

private def scenarioRecordFiniteFailures (ctx : CheckState) : IO Unit := do
  emit "lifecycle" "record-finite-failures"
  let body ← bodyFixture ctx "success_chat.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  removeIfExists (ctx.syncDir ++ "/capacity-release")
  ctx.storeMode.set "ok"
  setScenario ctx "slow-success"
  let rec1 ← newHookRecorder
  withRoute ctx { lifecycleHooks := recordingHooks rec1, maxInFlight := 1 } fun port => do
    let before ← snapshot ctx
    let firstTask ← IO.asTask (tcpExchangeRaw port (rawRequestAtPort ctx port body))
      _root_.Task.Priority.dedicated
    let arrived ← waitForRequestCount ctx (before.2 + 1) 400
    expect ctx "record-finite-failures.capacity.first_dispatched" arrived
    let hooksReady ← waitForCondition (do
      let log ← rec1.log.get
      pure (log.ingressStarts.size >= 1 && log.attemptStarts.size >= 1)) 400
    expect ctx "record-finite-failures.capacity.first_hooks_started" hooksReady
    let midSnapshot ← snapshot ctx
    let midLog ← rec1.log.get
    let secondResponse ← sendRawAtPort ctx port (rawRequestAtPort ctx port body)
    assertError ctx "record-finite-failures.capacity.second" secondResponse 502
      "upstream_failed" "server_error" none
    expectNat ctx "record-finite-failures.capacity.second.credential_lookup_delta"
      midSnapshot.1 (← ctx.lookups.get)
    expectNat ctx "record-finite-failures.capacity.second.upstream_request_delta"
      midSnapshot.2 (← stubRequestCount ctx)
    let afterSecondLog ← rec1.log.get
    expectEventSlice ctx "record-finite-failures.capacity.second" afterSecondLog
      midLog.events.size ["ingressStart", "ingressEnd"]
    expectNat ctx "record-finite-failures.capacity.second.ingress_start_delta"
      (midLog.ingressStarts.size + 1) afterSecondLog.ingressStarts.size
    expectNat ctx "record-finite-failures.capacity.second.ingress_end_delta"
      (midLog.ingressEnds.size + 1) afterSecondLog.ingressEnds.size
    expectNat ctx "record-finite-failures.capacity.second.attempt_start_delta"
      midLog.attemptStarts.size afterSecondLog.attemptStarts.size
    expectNat ctx "record-finite-failures.capacity.second.attempt_end_delta"
      midLog.attemptEnds.size afterSecondLog.attemptEnds.size
    let (secondStartFacts, secondStartHandle) :=
      ingressStartAt afterSecondLog midLog.ingressStarts.size
    let (secondEndHandle, secondEndFacts) :=
      ingressEndAt afterSecondLog midLog.ingressEnds.size
    expect ctx "record-finite-failures.capacity.second.surface_gateway"
      (secondStartFacts.surface == .gateway)
    expect ctx "record-finite-failures.capacity.second.start_handle_present"
      (ingressTokenPresent secondStartHandle)
    expect ctx "record-finite-failures.capacity.second.end_handle_matches"
      (secondEndHandle == secondStartHandle)
    expectIngressEnd ctx "record-finite-failures.capacity.second.end_facts"
      secondEndFacts .failed (some .finite)
    expectNat ctx "record-finite-failures.capacity.first_still_held_attempt_ends" 0
      afterSecondLog.attemptEnds.size
    expectNat ctx "record-finite-failures.capacity.first_still_held_ingress_ends" 1
      afterSecondLog.ingressEnds.size
    IO.FS.writeFile (ctx.syncDir ++ "/capacity-release") "go\n"
    let firstOutcome ← IO.wait firstTask
    match firstOutcome with
    | .ok (.ok bytes) =>
        let firstResponse := parseResponse bytes
        assertSuccess ctx "record-finite-failures.capacity.first" firstResponse
          successBody
    | .ok (.error detail) =>
        recordFailure ctx s!"record-finite-failures.capacity.first.transport: {detail}"
    | .error error =>
        recordFailure ctx s!"record-finite-failures.capacity.first.task: {error}"
    let completionReady ← waitForCondition (do
      let log ← rec1.log.get
      pure (log.attemptEnds.size >= 1 && log.ingressEnds.size >= 2)) 400
    expect ctx "record-finite-failures.capacity.first_hooks_completed"
      completionReady
    let finalLog ← rec1.log.get
    expect ctx "record-finite-failures.capacity.event_order"
      (finalLog.events.toList ==
        ["ingressStart", "attemptStart", "ingressStart", "ingressEnd",
         "attemptEnd", "ingressEnd"])
    expectNat ctx "record-finite-failures.capacity.final_ingress_starts" 2
      finalLog.ingressStarts.size
    expectNat ctx "record-finite-failures.capacity.final_ingress_ends" 2
      finalLog.ingressEnds.size
    expectNat ctx "record-finite-failures.capacity.final_attempt_starts" 1
      finalLog.attemptStarts.size
    expectNat ctx "record-finite-failures.capacity.final_attempt_ends" 1
      finalLog.attemptEnds.size
    let (firstStartFacts, firstStartHandle) := ingressStartAt finalLog 0
    let (firstAttemptFacts, firstAttemptHandle) := attemptStartAt finalLog 0
    let (firstAttemptEndHandle, firstAttemptEndObs) := attemptEndAt finalLog 0
    let (secondFinalEndHandle, secondFinalEndFacts) := ingressEndAt finalLog 0
    let (firstEndHandle, firstEndFacts) := ingressEndAt finalLog 1
    expect ctx "record-finite-failures.capacity.first.surface_gateway"
      (firstStartFacts.surface == .gateway)
    expectAttemptFacts ctx "record-finite-failures.capacity.first.attempt_start"
      firstAttemptFacts (some firstStartHandle)
    expect ctx "record-finite-failures.capacity.first.attempt_handle_present"
      (attemptTokenPresent firstAttemptHandle)
    expect ctx "record-finite-failures.capacity.first.attempt_end_handle_matches"
      (firstAttemptEndHandle == firstAttemptHandle)
    expectSuccessObservation ctx "record-finite-failures.capacity.first.observation"
      firstAttemptEndObs successBody
    expect ctx "record-finite-failures.capacity.first.ingress_end_handle_matches"
      (firstEndHandle == firstStartHandle)
    expectIngressEnd ctx "record-finite-failures.capacity.first.end_facts"
      firstEndFacts .completed (some .finite)
    expect ctx "record-finite-failures.capacity.second.end_handle_matches_final"
      (secondFinalEndHandle == secondStartHandle)
    expectIngressEnd ctx "record-finite-failures.capacity.second.end_facts_final"
      secondFinalEndFacts .failed (some .finite)
    expect ctx "record-finite-failures.capacity.start_tokens_distinct"
      (Llm.Instrumentation.IngressHandle.token? firstStartHandle !=
        Llm.Instrumentation.IngressHandle.token? secondStartHandle)
    expectNat ctx "record-finite-failures.capacity.final_credential_lookups"
      (before.1 + 1) (← ctx.lookups.get)
    expectNat ctx "record-finite-failures.capacity.final_upstream_requests"
      (before.2 + 1) (← stubRequestCount ctx)
  removeIfExists (ctx.syncDir ++ "/capacity-release")
  -- Credential refusal row.
  ctx.storeMode.set "missing"
  setScenario ctx "success"
  let rec2 ← newHookRecorder
  withRoute ctx { lifecycleHooks := recordingHooks rec2, maxInFlight := 1 } fun port => do
    let before ← snapshot ctx
    let response ← sendRawAtPort ctx port (rawRequestAtPort ctx port body)
    assertError ctx "record-finite-failures.credential" response 500
      "provider_credential_failed" "server_error" none
    expectNat ctx "record-finite-failures.credential.credential_lookups"
      (before.1 + 1) (← ctx.lookups.get)
    expectNat ctx "record-finite-failures.credential.upstream_requests"
      before.2 (← stubRequestCount ctx)
    let log ← rec2.log.get
    expect ctx "record-finite-failures.credential.event_order"
      (log.events.toList == ["ingressStart", "ingressEnd"])
    expectNat ctx "record-finite-failures.credential.ingress_starts" 1
      log.ingressStarts.size
    expectNat ctx "record-finite-failures.credential.ingress_ends" 1
      log.ingressEnds.size
    expectNat ctx "record-finite-failures.credential.attempt_starts" 0
      log.attemptStarts.size
    expectNat ctx "record-finite-failures.credential.attempt_ends" 0
      log.attemptEnds.size
    let (startFacts, startHandle) := ingressStartAt log 0
    let (endHandle, endFacts) := ingressEndAt log 0
    expect ctx "record-finite-failures.credential.surface_gateway"
      (startFacts.surface == .gateway)
    expect ctx "record-finite-failures.credential.start_handle_present"
      (ingressTokenPresent startHandle)
    expect ctx "record-finite-failures.credential.end_handle_matches"
      (endHandle == startHandle)
    expectIngressEnd ctx "record-finite-failures.credential.end_facts"
      endFacts .failed (some .finite)
    IO.sleep 60
    let settled ← rec2.log.get
    expect ctx "record-finite-failures.credential.no_double_end"
      (settled.events.size == log.events.size &&
       settled.ingressStarts.size == 1 && settled.ingressEnds.size == 1 &&
       settled.attemptStarts.size == 0 && settled.attemptEnds.size == 0)
  -- Dispatched upstream failure row.
  ctx.storeMode.set "ok"
  setScenario ctx "status-500"
  let rec3 ← newHookRecorder
  withRoute ctx { lifecycleHooks := recordingHooks rec3 } fun port => do
    let before ← snapshot ctx
    let response ← sendRawAtPort ctx port (rawRequestAtPort ctx port body)
    assertError ctx "record-finite-failures.upstream-500" response 500
      "synthetic_provider_code" "server_error" none
    expectNat ctx "record-finite-failures.upstream-500.credential_lookups"
      (before.1 + 1) (← ctx.lookups.get)
    expectNat ctx "record-finite-failures.upstream-500.upstream_requests"
      (before.2 + 1) (← stubRequestCount ctx)
    checkUpstreamRequest ctx "record-finite-failures.upstream-500" (before.2 + 1) body
    let log ← rec3.log.get
    expect ctx "record-finite-failures.upstream-500.event_order"
      (log.events.toList == ["ingressStart", "attemptStart", "attemptEnd", "ingressEnd"])
    expectNat ctx "record-finite-failures.upstream-500.ingress_starts" 1
      log.ingressStarts.size
    expectNat ctx "record-finite-failures.upstream-500.attempt_starts" 1
      log.attemptStarts.size
    expectNat ctx "record-finite-failures.upstream-500.attempt_ends" 1
      log.attemptEnds.size
    expectNat ctx "record-finite-failures.upstream-500.ingress_ends" 1
      log.ingressEnds.size
    let (istartFacts, istartHandle) := ingressStartAt log 0
    let (iendHandle, iendFacts) := ingressEndAt log 0
    let (astartFacts, astartHandle) := attemptStartAt log 0
    let (aendHandle, aendObs) := attemptEndAt log 0
    expect ctx "record-finite-failures.upstream-500.ingress_surface"
      (istartFacts.surface == .gateway)
    expect ctx "record-finite-failures.upstream-500.ingress_start_handle_present"
      (ingressTokenPresent istartHandle)
    expectAttemptFacts ctx "record-finite-failures.upstream-500.attempt_start"
      astartFacts (some istartHandle)
    expect ctx "record-finite-failures.upstream-500.attempt_handle_present"
      (attemptTokenPresent astartHandle)
    expect ctx "record-finite-failures.upstream-500.attempt_end_handle_matches"
      (aendHandle == astartHandle)
    match aendObs.outcome with
    | .providerError (some observedStatus) _ =>
        expectNat ctx "record-finite-failures.upstream-500.observation_status" 500
          observedStatus
    | other =>
        recordFailure ctx
          s!"record-finite-failures.upstream-500.observation_outcome: expected providerError (some 500), got {reprStr other}"
    expect ctx "record-finite-failures.upstream-500.observation_provider"
      (aendObs.provider == Llm.Deployment.ProviderId.deepSeek)
    expect ctx "record-finite-failures.upstream-500.observation_operation"
      (aendObs.operation == .chatCompletions)
    expectEq ctx "record-finite-failures.upstream-500.observation_model"
      "deepseek-chat" aendObs.requestedModel
    expect ctx "record-finite-failures.upstream-500.observation_deployment"
      (aendObs.deploymentId == some "deepseek-chat-main")
    expect ctx "record-finite-failures.upstream-500.ingress_end_handle_matches"
      (iendHandle == istartHandle)
    expectIngressEnd ctx "record-finite-failures.upstream-500.end_facts"
      iendFacts .failed (some .finite)
    IO.sleep 60
    let settled ← rec3.log.get
    expect ctx "record-finite-failures.upstream-500.no_extra_events"
      (settled.events.size == log.events.size &&
       settled.ingressStarts.size == 1 && settled.ingressEnds.size == 1 &&
       settled.attemptStarts.size == 1 && settled.attemptEnds.size == 1)
  -- Dispatched deadline row.
  ctx.storeMode.set "ok"
  setScenario ctx "deadline"
  let rec4 ← newHookRecorder
  withRoute ctx { lifecycleHooks := recordingHooks rec4, exchangeDeadlineMs := 250 }
      fun port => do
    let before ← snapshot ctx
    match ← tcpExchangeRawBounded port (rawRequestAtPort ctx port body) 3000 with
    | none =>
        recordFailure ctx "record-finite-failures.deadline.settle_timeout"
    | some (.error detail) =>
        recordFailure ctx s!"record-finite-failures.deadline.transport: {detail}"
    | some (.ok bytes) =>
        let response := parseResponse bytes
        assertError ctx "record-finite-failures.deadline" response 504
          "upstream_deadline_exceeded" "server_error" none
        expectNat ctx "record-finite-failures.deadline.credential_lookups"
          (before.1 + 1) (← ctx.lookups.get)
        expectNat ctx "record-finite-failures.deadline.upstream_requests"
          (before.2 + 1) (← stubRequestCount ctx)
        let log ← rec4.log.get
        expect ctx "record-finite-failures.deadline.event_order"
          (log.events.toList ==
            ["ingressStart", "attemptStart", "attemptEnd", "ingressEnd"])
        expectNat ctx "record-finite-failures.deadline.ingress_starts" 1
          log.ingressStarts.size
        expectNat ctx "record-finite-failures.deadline.attempt_starts" 1
          log.attemptStarts.size
        expectNat ctx "record-finite-failures.deadline.attempt_ends" 1
          log.attemptEnds.size
        expectNat ctx "record-finite-failures.deadline.ingress_ends" 1
          log.ingressEnds.size
        let (istartFacts, istartHandle) := ingressStartAt log 0
        let (iendHandle, iendFacts) := ingressEndAt log 0
        let (astartFacts, astartHandle) := attemptStartAt log 0
        let (aendHandle, aendObs) := attemptEndAt log 0
        expect ctx "record-finite-failures.deadline.ingress_surface"
          (istartFacts.surface == .gateway)
        expect ctx "record-finite-failures.deadline.ingress_start_handle_present"
          (ingressTokenPresent istartHandle)
        expectAttemptFacts ctx "record-finite-failures.deadline.attempt_start"
          astartFacts (some istartHandle)
        expect ctx "record-finite-failures.deadline.attempt_handle_present"
          (attemptTokenPresent astartHandle)
        expect ctx "record-finite-failures.deadline.attempt_end_handle_matches"
          (aendHandle == astartHandle)
        expect ctx "record-finite-failures.deadline.observation_outcome"
          (aendObs.outcome == .deadline)
        expect ctx "record-finite-failures.deadline.ingress_end_handle_matches"
          (iendHandle == istartHandle)
        expectIngressEnd ctx "record-finite-failures.deadline.end_facts"
          iendFacts .deadline (some .finite)
        IO.sleep 60
        let settled ← rec4.log.get
        expect ctx "record-finite-failures.deadline.no_double_end"
          (settled.events.size == log.events.size &&
           settled.ingressStarts.size == 1 && settled.ingressEnds.size == 1 &&
           settled.attemptStarts.size == 1 && settled.attemptEnds.size == 1)

private def scenarioRecordContainment (ctx : CheckState) : IO Unit := do
  emit "lifecycle" "record-containment"
  ctx.storeMode.set "ok"
  setScenario ctx "success"
  let body ← bodyFixture ctx "success_chat.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  for marker in exceptionMarkers do
    expect ctx ("record-containment.marker_detector_control." ++ marker)
      (containsSubstr ("prefix:" ++ marker ++ ":suffix") marker)
  -- Raw throwing callback controls for T1 (all four throw).
  let recThrow1 ← newHookRecorder
  let throwHooks1 := throwingHooks recThrow1
    { ingressStart := true, ingressEnd := true, attemptStart := true, attemptEnd := true }
  match ← caughtErrorMessage? (throwHooks1.ingressStart { surface := .gateway }) with
  | some message =>
      expect ctx "record-containment.throw.control.ingress_start"
        (containsSubstr message secretGatewayIngressStartMarker)
  | none => recordFailure ctx "record-containment.throw.control.ingress_start.missing"
  match ← caughtErrorMessage?
      (throwHooks1.ingressEnd Llm.Instrumentation.IngressHandle.none
        { outcome := .refused, mode := none }) with
  | some message =>
      expect ctx "record-containment.throw.control.ingress_end"
        (containsSubstr message secretGatewayIngressEndMarker)
  | none => recordFailure ctx "record-containment.throw.control.ingress_end.missing"
  match ← caughtErrorMessage? (throwHooks1.attemptStart defaultAttemptFacts) with
  | some message =>
      expect ctx "record-containment.throw.control.attempt_start"
        (containsSubstr message secretGatewayAttemptStartMarker)
  | none => recordFailure ctx "record-containment.throw.control.attempt_start.missing"
  match ← caughtErrorMessage?
      (throwHooks1.attemptEnd Llm.Instrumentation.AttemptHandle.none
        syntheticAttemptObservation) with
  | some message =>
      expect ctx "record-containment.throw.control.attempt_end"
        (containsSubstr message secretGatewayAttemptEndMarker)
  | none => recordFailure ctx "record-containment.throw.control.attempt_end.missing"
  -- Raw controls for T2 (starts return tokens, ends throw).
  let recThrow2 ← newHookRecorder
  let throwHooks2 := throwingHooks recThrow2
    { ingressEnd := true, attemptEnd := true }
  let rawIngressStart ← throwHooks2.ingressStart { surface := .gateway }
  expect ctx "record-containment.throw.control.t2_ingress_start_present"
    (ingressTokenPresent rawIngressStart)
  let rawAttemptStart ← throwHooks2.attemptStart defaultAttemptFacts
  expect ctx "record-containment.throw.control.t2_attempt_start_present"
    (attemptTokenPresent rawAttemptStart)
  match ← caughtErrorMessage?
      (throwHooks2.ingressEnd Llm.Instrumentation.IngressHandle.none
        { outcome := .refused, mode := none }) with
  | some message =>
      expect ctx "record-containment.throw.control.t2_ingress_end"
        (containsSubstr message secretGatewayIngressEndMarker)
  | none => recordFailure ctx "record-containment.throw.control.t2_ingress_end.missing"
  match ← caughtErrorMessage?
      (throwHooks2.attemptEnd Llm.Instrumentation.AttemptHandle.none
        syntheticAttemptObservation) with
  | some message =>
      expect ctx "record-containment.throw.control.t2_attempt_end"
        (containsSubstr message secretGatewayAttemptEndMarker)
  | none => recordFailure ctx "record-containment.throw.control.t2_attempt_end.missing"
  -- No-op control route responses.
  let noopSuccessRef ← IO.mkRef ({} : ParsedResponse)
  let noopRefusalRef ← IO.mkRef ({} : ParsedResponse)
  withRoute ctx ({} : ConfigArgs) fun port => do
    let success ← sendRawAtPort ctx port (rawRequestAtPort ctx port body)
    noopSuccessRef.set success
    let refusalRequest := buildRequest "POST" chatCompletionsPath "HTTP/1.1"
      (removeHeader (defaultHeadersAtPort port body) "Authorization") body
    let refusal ← sendRawAtPort ctx port refusalRequest
    noopRefusalRef.set refusal
    assertSuccess ctx "record-containment.noop.success" success successBody
    assertError ctx "record-containment.noop.refusal" refusal 401 "unauthorized"
      "authentication_error" none
  let noopSuccess ← noopSuccessRef.get
  let noopRefusal ← noopRefusalRef.get
  -- T1 route: all four callbacks record then throw.
  let rec1 ← newHookRecorder
  let hooks1 := throwingHooks rec1
    { ingressStart := true, ingressEnd := true, attemptStart := true, attemptEnd := true }
  withRoute ctx { lifecycleHooks := hooks1, maxInFlight := 1 } fun port => do
    let first ← sendRawAtPort ctx port (rawRequestAtPort ctx port body)
    expectSameResponse ctx "record-containment.t1.first" first noopSuccess
    assertSuccess ctx "record-containment.t1.first" first successBody
    expect ctx "record-containment.t1.first.not_error"
      (parseErrorEnvelope first.body).isNone
    let log1 ← rec1.log.get
    expect ctx "record-containment.t1.first.event_order"
      (log1.events.toList == ["ingressStart", "attemptStart", "attemptEnd", "ingressEnd"])
    expectNat ctx "record-containment.t1.first.ingress_starts" 1 log1.ingressStarts.size
    expectNat ctx "record-containment.t1.first.attempt_starts" 1 log1.attemptStarts.size
    expectNat ctx "record-containment.t1.first.attempt_ends" 1 log1.attemptEnds.size
    expectNat ctx "record-containment.t1.first.ingress_ends" 1 log1.ingressEnds.size
    let (istartFacts1, _istartHandle1) := ingressStartAt log1 0
    let (iendHandle1, iendFacts1) := ingressEndAt log1 0
    let (astartFacts1, _astartHandle1) := attemptStartAt log1 0
    let (aendHandle1, aendObs1) := attemptEndAt log1 0
    expect ctx "record-containment.t1.first.ingress_surface"
      (istartFacts1.surface == .gateway)
    expectAttemptFacts ctx "record-containment.t1.first.attempt_start"
      astartFacts1 (some Llm.Instrumentation.IngressHandle.none)
    expect ctx "record-containment.t1.first.attempt_end_handle_none"
      (aendHandle1 == Llm.Instrumentation.AttemptHandle.none)
    expectSuccessObservation ctx "record-containment.t1.first.observation"
      aendObs1 successBody
    expect ctx "record-containment.t1.first.ingress_end_handle_none"
      (iendHandle1 == Llm.Instrumentation.IngressHandle.none)
    expectIngressEnd ctx "record-containment.t1.first.end_facts"
      iendFacts1 .completed (some .finite)
    let text1 := hookRendered log1 ++ "\n" ++ (String.fromUTF8? first.body).getD "" ++
      "\n" ++ headersText first
    expectExceptionMarkersAbsent ctx "record-containment.t1.first" text1
    let second ← sendRawAtPort ctx port (rawRequestAtPort ctx port body)
    assertSuccess ctx "record-containment.t1.second" second successBody
    let log2 ← rec1.log.get
    expectNat ctx "record-containment.t1.second.ingress_starts" 2 log2.ingressStarts.size
    expectNat ctx "record-containment.t1.second.attempt_starts" 2 log2.attemptStarts.size
    expectNat ctx "record-containment.t1.second.attempt_ends" 2 log2.attemptEnds.size
    expectNat ctx "record-containment.t1.second.ingress_ends" 2 log2.ingressEnds.size
    expectEventSlice ctx "record-containment.t1.second" log2 4
      ["ingressStart", "attemptStart", "attemptEnd", "ingressEnd"]
    let (astartFacts2, _astartHandle2) := attemptStartAt log2 1
    let (aendHandle2, aendObs2) := attemptEndAt log2 1
    let (iendHandle2, iendFacts2) := ingressEndAt log2 1
    expectAttemptFacts ctx "record-containment.t1.second.attempt_start"
      astartFacts2 (some Llm.Instrumentation.IngressHandle.none)
    expect ctx "record-containment.t1.second.attempt_end_handle_none"
      (aendHandle2 == Llm.Instrumentation.AttemptHandle.none)
    expectSuccessObservation ctx "record-containment.t1.second.observation"
      aendObs2 successBody
    expect ctx "record-containment.t1.second.ingress_end_handle_none"
      (iendHandle2 == Llm.Instrumentation.IngressHandle.none)
    expectIngressEnd ctx "record-containment.t1.second.end_facts"
      iendFacts2 .completed (some .finite)
    let refusalRequest := buildRequest "POST" chatCompletionsPath "HTTP/1.1"
      (removeHeader (defaultHeadersAtPort port body) "Authorization") body
    let refusal ← sendRawAtPort ctx port refusalRequest
    expectSameResponse ctx "record-containment.t1.refusal" refusal noopRefusal
    assertError ctx "record-containment.t1.refusal" refusal 401 "unauthorized"
      "authentication_error" none
    let log3 ← rec1.log.get
    expectNat ctx "record-containment.t1.refusal.ingress_starts" 3 log3.ingressStarts.size
    expectNat ctx "record-containment.t1.refusal.attempt_starts" 2 log3.attemptStarts.size
    expectNat ctx "record-containment.t1.refusal.attempt_ends" 2 log3.attemptEnds.size
    expectNat ctx "record-containment.t1.refusal.ingress_ends" 3 log3.ingressEnds.size
    expectEventSlice ctx "record-containment.t1.refusal" log3 8
      ["ingressStart", "ingressEnd"]
    let (refusalEndHandle, refusalEndFacts) := ingressEndAt log3 2
    expect ctx "record-containment.t1.refusal.end_handle_none"
      (refusalEndHandle == Llm.Instrumentation.IngressHandle.none)
    expectIngressEnd ctx "record-containment.t1.refusal.end_facts"
      refusalEndFacts .refused none
    let text3 := hookRendered log3 ++ "\n" ++ (String.fromUTF8? refusal.body).getD "" ++
      "\n" ++ headersText refusal
    expectExceptionMarkersAbsent ctx "record-containment.t1.refusal" text3
    IO.sleep 60
    let settled ← rec1.log.get
    expect ctx "record-containment.t1.no_double_end"
      (settled.events.size == log3.events.size &&
       settled.ingressStarts.size == 3 && settled.ingressEnds.size == 3 &&
       settled.attemptStarts.size == 2 && settled.attemptEnds.size == 2)
  -- T2 route: starts return tokens, ends record then throw.
  let rec2 ← newHookRecorder
  let hooks2 := throwingHooks rec2 { ingressEnd := true, attemptEnd := true }
  withRoute ctx { lifecycleHooks := hooks2, maxInFlight := 1 } fun port => do
    let first ← sendRawAtPort ctx port (rawRequestAtPort ctx port body)
    expectSameResponse ctx "record-containment.t2.first" first noopSuccess
    assertSuccess ctx "record-containment.t2.first" first successBody
    expect ctx "record-containment.t2.first.not_error"
      (parseErrorEnvelope first.body).isNone
    let log1 ← rec2.log.get
    expect ctx "record-containment.t2.first.event_order"
      (log1.events.toList == ["ingressStart", "attemptStart", "attemptEnd", "ingressEnd"])
    expectNat ctx "record-containment.t2.first.ingress_starts" 1 log1.ingressStarts.size
    expectNat ctx "record-containment.t2.first.attempt_starts" 1 log1.attemptStarts.size
    expectNat ctx "record-containment.t2.first.attempt_ends" 1 log1.attemptEnds.size
    expectNat ctx "record-containment.t2.first.ingress_ends" 1 log1.ingressEnds.size
    let (istartFacts, istartHandle) := ingressStartAt log1 0
    let (iendHandle, iendFacts) := ingressEndAt log1 0
    let (astartFacts, astartHandle) := attemptStartAt log1 0
    let (aendHandle, aendObs) := attemptEndAt log1 0
    expect ctx "record-containment.t2.first.ingress_surface"
      (istartFacts.surface == .gateway)
    expect ctx "record-containment.t2.first.ingress_start_present"
      (ingressTokenPresent istartHandle)
    expect ctx "record-containment.t2.first.attempt_start_present"
      (attemptTokenPresent astartHandle)
    expect ctx "record-containment.t2.first.start_tokens_distinct"
      (Llm.Instrumentation.IngressHandle.token? istartHandle !=
        Llm.Instrumentation.AttemptHandle.token? astartHandle)
    expectAttemptFacts ctx "record-containment.t2.first.attempt_start"
      astartFacts (some istartHandle)
    expect ctx "record-containment.t2.first.attempt_end_handle_matches"
      (aendHandle == astartHandle)
    expectSuccessObservation ctx "record-containment.t2.first.observation"
      aendObs successBody
    expect ctx "record-containment.t2.first.ingress_end_handle_matches"
      (iendHandle == istartHandle)
    expect ctx "record-containment.t2.first.ingress_end_handle_token"
      ((Llm.Instrumentation.IngressHandle.token? iendHandle ==
          Llm.Instrumentation.IngressHandle.token? istartHandle) &&
        ingressTokenPresent istartHandle)
    expectIngressEnd ctx "record-containment.t2.first.end_facts"
      iendFacts .completed (some .finite)
    let text1 := hookRendered log1 ++ "\n" ++ (String.fromUTF8? first.body).getD "" ++
      "\n" ++ headersText first
    expectExceptionMarkersAbsent ctx "record-containment.t2.first" text1
    let second ← sendRawAtPort ctx port (rawRequestAtPort ctx port body)
    assertSuccess ctx "record-containment.t2.second" second successBody
    let log2 ← rec2.log.get
    expectNat ctx "record-containment.t2.second.ingress_starts" 2 log2.ingressStarts.size
    expectNat ctx "record-containment.t2.second.attempt_starts" 2 log2.attemptStarts.size
    expectNat ctx "record-containment.t2.second.attempt_ends" 2 log2.attemptEnds.size
    expectNat ctx "record-containment.t2.second.ingress_ends" 2 log2.ingressEnds.size
    expectEventSlice ctx "record-containment.t2.second" log2 4
      ["ingressStart", "attemptStart", "attemptEnd", "ingressEnd"]
    let (istartFacts2, istartHandle2) := ingressStartAt log2 1
    let (iendHandle2, iendFacts2) := ingressEndAt log2 1
    let (astartFacts2, astartHandle2) := attemptStartAt log2 1
    let (aendHandle2, aendObs2) := attemptEndAt log2 1
    expect ctx "record-containment.t2.second.ingress_surface"
      (istartFacts2.surface == .gateway)
    expectAttemptFacts ctx "record-containment.t2.second.attempt_start"
      astartFacts2 (some istartHandle2)
    expect ctx "record-containment.t2.second.attempt_end_handle_matches"
      (aendHandle2 == astartHandle2)
    expectSuccessObservation ctx "record-containment.t2.second.observation"
      aendObs2 successBody
    expect ctx "record-containment.t2.second.ingress_end_handle_matches"
      (iendHandle2 == istartHandle2)
    expectIngressEnd ctx "record-containment.t2.second.end_facts"
      iendFacts2 .completed (some .finite)
    let text2 := hookRendered log2 ++ "\n" ++ (String.fromUTF8? second.body).getD "" ++
      "\n" ++ headersText second
    expectExceptionMarkersAbsent ctx "record-containment.t2.second" text2

private def scenarioRecordNoopParity (ctx : CheckState) : IO Unit := do
  emit "lifecycle" "record-noop-parity"
  ctx.storeMode.set "ok"
  setScenario ctx "success"
  let body ← bodyFixture ctx "success_chat.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  let beforeAll ← snapshot ctx
  let defaultSuccessRef ← IO.mkRef ({} : ParsedResponse)
  let defaultRefusalRef ← IO.mkRef ({} : ParsedResponse)
  let defaultConfig ← makeDefaultLifecycleConfig ctx
  withConfig ctx defaultConfig fun port => do
    let beforeSuccess ← snapshot ctx
    let success ← sendRawAtPort ctx port (rawRequestAtPort ctx port body)
    defaultSuccessRef.set success
    assertSuccess ctx "record-noop-parity.default.success" success successBody
    expectDispatched ctx "record-noop-parity.default.success" beforeSuccess
    checkUpstreamRequest ctx "record-noop-parity.default.success"
      (beforeSuccess.2 + 1) body
    let beforeRefusal ← snapshot ctx
    let refusalRequest := buildRequest "POST" chatCompletionsPath "HTTP/1.1"
      (removeHeader (defaultHeadersAtPort port body) "Authorization") body
    let refusal ← sendRawAtPort ctx port refusalRequest
    defaultRefusalRef.set refusal
    assertError ctx "record-noop-parity.default.refusal" refusal 401 "unauthorized"
      "authentication_error" none
    expectNoProvider ctx "record-noop-parity.default.refusal" beforeRefusal
  let explicitSuccessRef ← IO.mkRef ({} : ParsedResponse)
  let explicitRefusalRef ← IO.mkRef ({} : ParsedResponse)
  withRoute ctx { lifecycleHooks := Llm.Instrumentation.Hooks.noop } fun port => do
    let beforeSuccess ← snapshot ctx
    let success ← sendRawAtPort ctx port (rawRequestAtPort ctx port body)
    explicitSuccessRef.set success
    assertSuccess ctx "record-noop-parity.explicit.success" success successBody
    expectDispatched ctx "record-noop-parity.explicit.success" beforeSuccess
    checkUpstreamRequest ctx "record-noop-parity.explicit.success"
      (beforeSuccess.2 + 1) body
    let beforeRefusal ← snapshot ctx
    let refusalRequest := buildRequest "POST" chatCompletionsPath "HTTP/1.1"
      (removeHeader (defaultHeadersAtPort port body) "Authorization") body
    let refusal ← sendRawAtPort ctx port refusalRequest
    explicitRefusalRef.set refusal
    assertError ctx "record-noop-parity.explicit.refusal" refusal 401 "unauthorized"
      "authentication_error" none
    expectNoProvider ctx "record-noop-parity.explicit.refusal" beforeRefusal
  let defaultSuccess ← defaultSuccessRef.get
  let defaultRefusal ← defaultRefusalRef.get
  let explicitSuccess ← explicitSuccessRef.get
  let explicitRefusal ← explicitRefusalRef.get
  expect ctx "record-noop-parity.success_status_equal"
    (defaultSuccess.status == explicitSuccess.status)
  expect ctx "record-noop-parity.success_headers_equal"
    (defaultSuccess.headers == explicitSuccess.headers)
  expect ctx "record-noop-parity.success_body_equal"
    (defaultSuccess.body == explicitSuccess.body &&
      defaultSuccess.body == successBody)
  expect ctx "record-noop-parity.refusal_status_equal"
    (defaultRefusal.status == explicitRefusal.status)
  expect ctx "record-noop-parity.refusal_headers_equal"
    (defaultRefusal.headers == explicitRefusal.headers)
  expect ctx "record-noop-parity.refusal_body_equal"
    (defaultRefusal.body == explicitRefusal.body)
  let lookups ← ctx.lookups.get
  let requests ← stubRequestCount ctx
  expectNat ctx "record-noop-parity.total_credential_lookups"
    (beforeAll.1 + 2) lookups
  expectNat ctx "record-noop-parity.total_upstream_requests"
    (beforeAll.2 + 2) requests
  let headersEqual :=
    defaultSuccess.headers == explicitSuccess.headers &&
    defaultRefusal.headers == explicitRefusal.headers
  emit "record_noop_parity_headers_equal" (toString headersEqual)
  emit "record_noop_parity_credential_lookups" (toString lookups)
  emit "record_noop_parity_upstream_requests" (toString requests)

private def scenarioRecordConcurrent (ctx : CheckState) : IO Unit := do
  emit "lifecycle" "record-concurrent"
  let body ← bodyFixture ctx "success_chat.json"
  let successBody ← bodyFixture ctx "responses/success.json"
  -- Row 1: two concurrent finite requests.
  removeIfExists (ctx.syncDir ++ "/capacity-release")
  ctx.storeMode.set "ok"
  setScenario ctx "slow-success"
  let rec1 ← newHookRecorder
  withRoute ctx { lifecycleHooks := recordingHooks rec1, maxInFlight := 2 } fun port => do
    let before ← snapshot ctx
    let request := rawRequestAtPort ctx port body
    let task1 ← IO.asTask (tcpExchangeRaw port request) _root_.Task.Priority.dedicated
    let task2 ← IO.asTask (tcpExchangeRaw port request) _root_.Task.Priority.dedicated
    let arrived ← waitForRequestCount ctx (before.2 + 2) 400
    expect ctx "record-concurrent.finite.both_dispatched" arrived
    let hooksReady ← waitForCondition (do
      let log ← rec1.log.get
      pure (log.ingressStarts.size >= 2 && log.attemptStarts.size >= 2)) 400
    expect ctx "record-concurrent.finite.both_hooks_started" hooksReady
    let midLog ← rec1.log.get
    expectNat ctx "record-concurrent.finite.no_attempt_end_while_held" 0
      midLog.attemptEnds.size
    expectNat ctx "record-concurrent.finite.no_ingress_end_while_held" 0
      midLog.ingressEnds.size
    IO.FS.writeFile (ctx.syncDir ++ "/capacity-release") "go\n"
    let outcome1 ← IO.wait task1
    let outcome2 ← IO.wait task2
    match outcome1 with
    | .ok (.ok bytes) =>
        assertSuccess ctx "record-concurrent.finite.first" (parseResponse bytes)
          successBody
    | .ok (.error detail) =>
        recordFailure ctx s!"record-concurrent.finite.first.transport: {detail}"
    | .error error =>
        recordFailure ctx s!"record-concurrent.finite.first.task: {error}"
    match outcome2 with
    | .ok (.ok bytes) =>
        expect ctx "record-concurrent.finite.second_body"
          ((parseResponse bytes).body == successBody)
    | .ok (.error detail) =>
        recordFailure ctx s!"record-concurrent.finite.second.transport: {detail}"
    | .error error =>
        recordFailure ctx s!"record-concurrent.finite.second.task: {error}"
    expectNat ctx "record-concurrent.finite.credential_lookups" (before.1 + 2)
      (← ctx.lookups.get)
    expectNat ctx "record-concurrent.finite.upstream_requests" (before.2 + 2)
      (← stubRequestCount ctx)
    let completionReady ← waitForCondition (do
      let log ← rec1.log.get
      pure (log.attemptEnds.size >= 2 && log.ingressEnds.size >= 2)) 400
    expect ctx "record-concurrent.finite.hooks_completed" completionReady
    let log ← rec1.log.get
    expectNat ctx "record-concurrent.finite.ingress_starts" 2 log.ingressStarts.size
    expectNat ctx "record-concurrent.finite.attempt_starts" 2 log.attemptStarts.size
    expectNat ctx "record-concurrent.finite.attempt_ends" 2 log.attemptEnds.size
    expectNat ctx "record-concurrent.finite.ingress_ends" 2 log.ingressEnds.size
    let (i1f, i1h) := ingressStartAt log 0
    let (i2f, i2h) := ingressStartAt log 1
    let (a1f, a1h) := attemptStartAt log 0
    let (a2f, a2h) := attemptStartAt log 1
    let (ae1h, ae1o) := attemptEndAt log 0
    let (ae2h, ae2o) := attemptEndAt log 1
    let (ie1h, ie1f) := ingressEndAt log 0
    let (ie2h, ie2f) := ingressEndAt log 1
    expect ctx "record-concurrent.finite.ingress_surface_1" (i1f.surface == .gateway)
    expect ctx "record-concurrent.finite.ingress_surface_2" (i2f.surface == .gateway)
    let startTokens : List (Option USize) :=
      [Llm.Instrumentation.IngressHandle.token? i1h,
       Llm.Instrumentation.IngressHandle.token? i2h,
       Llm.Instrumentation.AttemptHandle.token? a1h,
       Llm.Instrumentation.AttemptHandle.token? a2h]
    expect ctx "record-concurrent.finite.start_tokens_pairwise_distinct"
      (optionTokensDistinct startTokens)
    expectAttemptFactsFields ctx "record-concurrent.finite.attempt_facts_1" a1f
    expectAttemptFactsFields ctx "record-concurrent.finite.attempt_facts_2" a2f
    expect ctx "record-concurrent.finite.parent_present_1" a1f.parent.isSome
    expect ctx "record-concurrent.finite.parent_present_2" a2f.parent.isSome
    let parents := [a1f.parent, a2f.parent]
    expect ctx "record-concurrent.finite.parent_bijection"
      (parents.all (fun parent => parent.isSome) &&
       countInList parents (some i1h) == 1 &&
       countInList parents (some i2h) == 1 &&
       parents.all (fun parent => parent == some i1h || parent == some i2h))
    expect ctx "record-concurrent.finite.attempt_end_bijection"
      (listBijection [a1h, a2h] [ae1h, ae2h])
    expect ctx "record-concurrent.finite.ingress_end_bijection"
      (listBijection [i1h, i2h] [ie1h, ie2h])
    expectSuccessObservation ctx "record-concurrent.finite.observation_1" ae1o successBody
    expectSuccessObservation ctx "record-concurrent.finite.observation_2" ae2o successBody
    expectIngressEnd ctx "record-concurrent.finite.end_facts_1" ie1f .completed
      (some .finite)
    expectIngressEnd ctx "record-concurrent.finite.end_facts_2" ie2f .completed
      (some .finite)
    for ih in [i1h, i2h] do
      match attemptStartEntryByParent? log ih with
      | none =>
          recordFailure ctx "record-concurrent.finite.correlation_attempt_missing"
      | some (_, ah) =>
          expect ctx "record-concurrent.finite.correlation_order"
            (chainOrdered (ingressStartIndex? log ih)
              (attemptStartIndexByParent? log ih)
              (attemptEndIndex? log ah) (ingressEndIndex? log ih))
          expect ctx "record-concurrent.finite.correlation_attempt_handle_order"
            (chainOrdered (ingressStartIndex? log ih)
              (attemptStartIndex? log ah) (attemptEndIndex? log ah)
              (ingressEndIndex? log ih))
    IO.sleep 60
    let settled ← rec1.log.get
    expect ctx "record-concurrent.finite.no_extra_events"
      (settled.events.size == log.events.size &&
       settled.ingressStarts.size == 2 && settled.ingressEnds.size == 2 &&
       settled.attemptStarts.size == 2 && settled.attemptEnds.size == 2)
  removeIfExists (ctx.syncDir ++ "/capacity-release")
  -- Row 2: held finite request with concurrent refusal.
  removeIfExists (ctx.syncDir ++ "/capacity-release")
  ctx.storeMode.set "ok"
  setScenario ctx "slow-success"
  let rec2 ← newHookRecorder
  withRoute ctx { lifecycleHooks := recordingHooks rec2, maxInFlight := 2 } fun port => do
    let before ← snapshot ctx
    let heldTask ← IO.asTask (tcpExchangeRaw port (rawRequestAtPort ctx port body))
      _root_.Task.Priority.dedicated
    let arrived ← waitForRequestCount ctx (before.2 + 1) 400
    expect ctx "record-concurrent.held.refusal.held_dispatched" arrived
    let hooksReady ← waitForCondition (do
      let log ← rec2.log.get
      pure (log.ingressStarts.size >= 1 && log.attemptStarts.size >= 1)) 400
    expect ctx "record-concurrent.held.refusal.held_hooks_started" hooksReady
    let midLog ← rec2.log.get
    let refusalRequest := buildRequest "POST" chatCompletionsPath "HTTP/1.1"
      (removeHeader (defaultHeadersAtPort port body) "Authorization") body
    let refusal ← sendRawAtPort ctx port refusalRequest
    assertError ctx "record-concurrent.held.refusal" refusal 401 "unauthorized"
      "authentication_error" none
    let afterRefusalLog ← rec2.log.get
    expectEventSlice ctx "record-concurrent.held.refusal" afterRefusalLog
      midLog.events.size ["ingressStart", "ingressEnd"]
    expectNat ctx "record-concurrent.held.refusal.ingress_start_delta"
      (midLog.ingressStarts.size + 1) afterRefusalLog.ingressStarts.size
    expectNat ctx "record-concurrent.held.refusal.ingress_end_delta"
      (midLog.ingressEnds.size + 1) afterRefusalLog.ingressEnds.size
    expectNat ctx "record-concurrent.held.refusal.attempt_start_delta"
      midLog.attemptStarts.size afterRefusalLog.attemptStarts.size
    expectNat ctx "record-concurrent.held.refusal.attempt_end_delta" 0
      afterRefusalLog.attemptEnds.size
    let (refusalStartFacts, refusalStartHandle) :=
      ingressStartAt afterRefusalLog midLog.ingressStarts.size
    let (refusalEndHandle, refusalEndFacts) :=
      ingressEndAt afterRefusalLog midLog.ingressEnds.size
    let (heldStartFacts, heldStartHandle) := ingressStartAt afterRefusalLog 0
    let (heldAttemptFacts, heldAttemptHandle) := attemptStartAt afterRefusalLog 0
    expect ctx "record-concurrent.held.refusal.surface_gateway"
      (refusalStartFacts.surface == .gateway)
    expect ctx "record-concurrent.held.refusal.start_handle_present"
      (ingressTokenPresent refusalStartHandle)
    expect ctx "record-concurrent.held.refusal.end_handle_matches"
      (refusalEndHandle == refusalStartHandle)
    expectIngressEnd ctx "record-concurrent.held.refusal.end_facts"
      refusalEndFacts .refused none
    expect ctx "record-concurrent.held.refusal.refusal_token_distinct"
      (Llm.Instrumentation.IngressHandle.token? refusalStartHandle !=
        Llm.Instrumentation.IngressHandle.token? heldStartHandle &&
       Llm.Instrumentation.IngressHandle.token? refusalStartHandle !=
        Llm.Instrumentation.AttemptHandle.token? heldAttemptHandle)
    expect ctx "record-concurrent.held.refusal.held_not_ended"
      (heldStartFacts.surface == .gateway &&
       afterRefusalLog.attemptEnds.size == 0 &&
       afterRefusalLog.ingressEnds.size == 1)
    IO.FS.writeFile (ctx.syncDir ++ "/capacity-release") "go\n"
    let heldOutcome ← IO.wait heldTask
    match heldOutcome with
    | .ok (.ok bytes) =>
        assertSuccess ctx "record-concurrent.held.first" (parseResponse bytes)
          successBody
    | .ok (.error detail) =>
        recordFailure ctx s!"record-concurrent.held.first.transport: {detail}"
    | .error error =>
        recordFailure ctx s!"record-concurrent.held.first.task: {error}"
    let completionReady ← waitForCondition (do
      let log ← rec2.log.get
      pure (log.attemptEnds.size >= 1 && log.ingressEnds.size >= 2)) 400
    expect ctx "record-concurrent.held.hooks_completed" completionReady
    let finalLog ← rec2.log.get
    expectNat ctx "record-concurrent.held.ingress_starts" 2 finalLog.ingressStarts.size
    expectNat ctx "record-concurrent.held.ingress_ends" 2 finalLog.ingressEnds.size
    expectNat ctx "record-concurrent.held.attempt_starts" 1 finalLog.attemptStarts.size
    expectNat ctx "record-concurrent.held.attempt_ends" 1 finalLog.attemptEnds.size
    expect ctx "record-concurrent.held.event_order"
      (finalLog.events.toList ==
        ["ingressStart", "attemptStart", "ingressStart", "ingressEnd",
         "attemptEnd", "ingressEnd"])
    let (heldAttemptEndHandle, heldAttemptEndObs) := attemptEndAt finalLog 0
    let (heldIngressEndHandle, heldIngressEndFacts) := ingressEndAt finalLog 1
    let (refusalFinalEndHandle, refusalFinalEndFacts) := ingressEndAt finalLog 0
    expectAttemptFacts ctx "record-concurrent.held.attempt_start"
      heldAttemptFacts (some heldStartHandle)
    expect ctx "record-concurrent.held.attempt_end_handle_matches"
      (heldAttemptEndHandle == heldAttemptHandle)
    expectSuccessObservation ctx "record-concurrent.held.observation"
      heldAttemptEndObs successBody
    expect ctx "record-concurrent.held.ingress_end_handle_matches"
      (heldIngressEndHandle == heldStartHandle)
    expectIngressEnd ctx "record-concurrent.held.end_facts"
      heldIngressEndFacts .completed (some .finite)
    expect ctx "record-concurrent.held.refusal_end_matches"
      (refusalFinalEndHandle == refusalStartHandle)
    expectIngressEnd ctx "record-concurrent.held.refusal_end_facts"
      refusalFinalEndFacts .refused none
    expect ctx "record-concurrent.held.refusal_handle_never_crossed"
      (refusalStartHandle != heldStartHandle &&
       heldAttemptFacts.parent != some refusalStartHandle &&
       heldIngressEndHandle != refusalStartHandle)
    expectNat ctx "record-concurrent.held.credential_lookups" (before.1 + 1)
      (← ctx.lookups.get)
    expectNat ctx "record-concurrent.held.upstream_requests" (before.2 + 1)
      (← stubRequestCount ctx)
  removeIfExists (ctx.syncDir ++ "/capacity-release")

private def scenarioRecordPayloadFree (ctx : CheckState) : IO Unit := do
  emit "lifecycle" "record-payload-free"
  ctx.storeMode.set "ok"
  setScenario ctx "success"
  let rec ← newHookRecorder
  withRoute ctx { lifecycleHooks := recordingHooks rec } fun port => do
    let body ← bodyFixture ctx "success_chat.json"
    let successBody ← bodyFixture ctx "responses/success.json"
    let before ← snapshot ctx
    let success ← sendRawAtPort ctx port (rawRequestAtPort ctx port body)
    assertSuccess ctx "record-payload-free.success" success successBody
    let refusalRequest := buildRequest "POST" chatCompletionsPath "HTTP/1.1"
      (removeHeader (defaultHeadersAtPort port body) "Authorization") body
    let refusal ← sendRawAtPort ctx port refusalRequest
    assertError ctx "record-payload-free.refusal" refusal 401 "unauthorized"
      "authentication_error" none
    expectNat ctx "record-payload-free.credential_lookups" (before.1 + 1)
      (← ctx.lookups.get)
    expectNat ctx "record-payload-free.upstream_requests" (before.2 + 1)
      (← stubRequestCount ctx)
    let log ← rec.log.get
    expectNat ctx "record-payload-free.ingress_start_count" 2 log.ingressStarts.size
    expectNat ctx "record-payload-free.attempt_start_count" 1 log.attemptStarts.size
    expectNat ctx "record-payload-free.attempt_end_count" 1 log.attemptEnds.size
    expectNat ctx "record-payload-free.ingress_end_count" 2 log.ingressEnds.size
    expect ctx "record-payload-free.happy_and_refused_present"
      (log.events.toList ==
        ["ingressStart", "attemptStart", "attemptEnd", "ingressEnd",
         "ingressStart", "ingressEnd"] &&
       log.ingressStarts.size == 2 && log.attemptStarts.size == 1 &&
       log.attemptEnds.size == 1 && log.ingressEnds.size == 2)
    let strings : List String := log.ordered.toList ++ log.rendered.toList
    let requestText ← readFixtureText ctx "requests/success_chat.json"
    let responseText ← readFixtureText ctx "responses/success.json"
    let origin := s!"https://127.0.0.1:{ctx.stubPort}"
    let authControl := "Authorization: Bearer " ++ bearerSecret
    let entries : List (String × String × String) := [
      ("request_body", "Synthetic gateway request.", requestText),
      ("request_temperature", "temperature", requestText),
      ("request_messages", "messages", requestText),
      ("response_body", "Synthetic gateway answer.", responseText),
      ("response_id", "chatcmpl-syn-gateway-1", responseText),
      ("response_choices", "choices", responseText),
      ("url_scheme", "https://", origin),
      ("loopback_host", "127.0.0.1", origin),
      ("upstream_path", "/chat/completions", "/chat/completions"),
      ("ingress_path", "/deepseek/v1/chat/completions", chatCompletionsPath),
      ("header_authorization", "Authorization", authControl),
      ("header_bearer", "Bearer ", authControl),
      ("caller_bearer", bearerSecret, authControl),
      ("provider_secret", providerSecret, providerSecret),
      ("exception_ingress_start", secretGatewayIngressStartMarker,
        secretGatewayIngressStartMarker),
      ("exception_ingress_end", secretGatewayIngressEndMarker,
        secretGatewayIngressEndMarker),
      ("exception_attempt_start", secretGatewayAttemptStartMarker,
        secretGatewayAttemptStartMarker),
      ("exception_attempt_end", secretGatewayAttemptEndMarker,
        secretGatewayAttemptEndMarker)
    ]
    for entry in entries do
      let (label, marker, control) := entry
      expect ctx s!"record-payload-free.absent.{label}"
        (strings.all fun text => !containsSubstr text marker)
      expect ctx s!"record-payload-free.detector_control.{label}"
        (containsSubstr control marker)
    let providerValue :=
      Llm.Deployment.ProviderId.value Llm.Deployment.ProviderId.deepSeek
    let benignValues : List (String × String) := [
      ("deployment_id", "deepseek-chat-main"),
      ("provider_value", providerValue),
      ("operation", "chatCompletions"),
      ("mode", "finite"),
      ("usage_role", "owner"),
      ("surface", "gateway"),
      ("completed", "completed"),
      ("refused", "refused"),
      ("model", "deepseek-chat")
    ]
    for entry in benignValues do
      let (label, value) := entry
      expect ctx s!"record-payload-free.benign_present.{label}"
        (strings.any fun text => containsSubstr text value)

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
  | "stream-late-claim" => scenarioStreamLateClaim ctx
  | "stream-pending-limit" => scenarioStreamPendingLimit ctx
  | "stream-response-bound" => scenarioStreamResponseBound ctx
  | "stream-early-close" => scenarioStreamEarlyClose ctx
  | "stream-delivery-distinction" => scenarioStreamDeliveryDistinction ctx
  | "stream-deadline-races" => scenarioStreamDeadlineRaces ctx
  | "record-refusals" => scenarioRecordRefusals ctx
  | "record-finite" => scenarioRecordFinite ctx
  | "record-finite-failures" => scenarioRecordFiniteFailures ctx
  | "record-containment" => scenarioRecordContainment ctx
  | "record-noop-parity" => scenarioRecordNoopParity ctx
  | "record-concurrent" => scenarioRecordConcurrent ctx
  | "record-payload-free" => scenarioRecordPayloadFree ctx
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
  "stream-sibling-isolation", "stream-late-claim",
  "stream-pending-limit", "stream-response-bound", "stream-early-close",
  "stream-delivery-distinction", "stream-deadline-races",
  "record-refusals", "record-finite", "record-finite-failures",
  "record-containment", "record-noop-parity", "record-concurrent",
  "record-payload-free"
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
      "stream-response-bound", "stream-early-close", "stream-delivery-distinction",
      "stream-deadline-races"]
  | "lifecycle" => ["record-refusals", "record-finite", "record-finite-failures",
      "record-containment", "record-noop-parity", "record-concurrent",
      "record-payload-free"]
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
          let records ← IO.mkRef (#[] : Array Delivery.GatewayExchangeRecord)
          let config ← makeConfig {
            port := 0
            stubPort := stubPort
            caFile := caFile
            fixturesDir := fixturesDir
            syncDir := syncDir
            lookups := lookups
            storeMode := storeMode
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
