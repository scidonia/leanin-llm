import Llm

open Llm.Error
open Llm.Limits
open Llm.Deployment
open Llm.Request

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

partial def findRepoRoot (start : System.FilePath) (fuel : Nat) : IO System.FilePath := do
  if ← System.FilePath.isDir
      (start / "tests" / "fixtures" / "providers" / "openai_responses") then
    pure start
  else
    match start.parent with
    | some parent =>
        if fuel == 0 then
          throw <| IO.userError s!"could not locate repository root from {start.toString}"
        else findRepoRoot parent (fuel - 1)
    | none =>
        throw <| IO.userError s!"could not locate repository root from {start.toString}"

def readFixtureBytes (root : System.FilePath) (name : String) : IO ByteArray := do
  let path := root / "tests" / "fixtures" / "providers" / "openai_responses" / name
  let bytes ← IO.FS.readBinFile path
  ensure (!bytes.isEmpty) s!"openai_responses/{name}: fixture is empty"
  match String.fromUTF8? bytes with
  | some _ => pure bytes
  | none => throw <| IO.userError s!"openai_responses/{name}: fixture is not valid UTF-8"

def expectOk {α : Type} (name : String) (res : Except Error α) : IO α := do
  match res with
  | .ok value => pure value
  | .error error =>
      throw <| IO.userError
        s!"{name}: expected ok, got {error.code.wireName} param {repr error.param}"

def expectRefusal {α : Type} (name : String) (res : Except Error α)
    (code : ErrorCode) (param : Option String) : IO Unit := do
  match res with
  | .ok _ => throw <| IO.userError s!"{name}: expected {code.wireName}, got ok"
  | .error error =>
      ensure (error.code == code)
        s!"{name}: expected {code.wireName}, got {error.code.wireName}"
      ensure (error.param == param)
        s!"{name}: expected param {repr param}, got {repr error.param}"

def admitString (providerName : String) (operation : Operation) (body : String)
    (headers : List (String × String) := [])
    (limits : RequestLimits := RequestLimits.default) :
    IO (Except Error Llm.Request.ValidatedRequest) := do
  let provider ← expectOk s!"provider {providerName}" (ProviderId.ofString providerName)
  pure (Llm.Request.admit limits {
    provider := provider
    operation := operation
    body := body.toUTF8
    nativeHeaders := headers
  })

def expectAcceptedBytes (name : String) (bytes : ByteArray) (model : String)
    (mode : Mode) : IO Llm.Request.RequestSummary := do
  let provider ← expectOk s!"{name}: provider openai" (ProviderId.ofString "openai")
  ensure (ProviderId.value provider == "openai")
    s!"{name}: provider wire name control failed for openai"
  match Llm.Request.admit RequestLimits.default {
      provider := provider
      operation := .responses
      body := bytes
      nativeHeaders := []
    } with
  | .error error =>
      throw <| IO.userError
        s!"{name}: expected admitted summary, got {error.code.wireName} param {repr error.param}"
  | .ok request =>
      let summary := Llm.Request.summary request
      ensure (summary.provider == provider)
        s!"{name}: summary provider differs from openai"
      ensure (ProviderId.value summary.provider == "openai")
        s!"{name}: summary provider wire name {ProviderId.value summary.provider}, expected openai"
      ensure (summary.operation == .responses)
        s!"{name}: summary operation {repr summary.operation}, expected responses"
      ensure (summary.requestedModel == model)
        s!"{name}: summary requestedModel {repr summary.requestedModel}, expected {repr model}"
      ensure (summary.mode == mode)
        s!"{name}: summary mode {repr summary.mode}, expected {repr mode}"
      ensure (summary.bodyBytesCount == bytes.size)
        s!"{name}: summary bodyBytesCount {summary.bodyBytesCount}, expected {bytes.size}"
      ensure (summary.nativeHeaderCount == 0)
        s!"{name}: summary nativeHeaderCount {summary.nativeHeaderCount}, expected 0"
      pure summary

def expectAccepted (name body model : String) (mode : Mode) :
    IO Llm.Request.RequestSummary :=
  expectAcceptedBytes name body.toUTF8 model mode

def expectResponsesRefusal (name body : String) (code : ErrorCode)
    (param : Option String) : IO Unit := do
  let res ← admitString "openai" .responses body
  expectRefusal name res code param

def main : IO Unit := do
  -- Accepted OpenAI Responses shapes: omitted, false and true stream, string and array input,
  -- inert extensions and trailing whitespace; summary bodyBytesCount equals the input UTF-8
  -- byte count.
  let minimalBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic responses admission prompt\"}"
  ensure (containsSubstr minimalBody "\"input\":\"synthetic responses admission prompt\"")
    "responses minimal body: missing input control"
  let _ ← expectAccepted "openai responses omitted stream" minimalBody "gpt-syn-responses" .finite

  let falseBody :=
    "{\"model\":\"gpt-syn-responses\",\"stream\":false,\"input\":\"synthetic responses finite prompt\"}"
  ensure (containsSubstr falseBody "\"stream\":false")
    "responses stream false: missing stream false control"
  let _ ← expectAccepted "responses stream false" falseBody "gpt-syn-responses" .finite

  let trueBody :=
    "{\"model\":\"gpt-syn-responses\",\"stream\":true,\"input\":\"synthetic responses stream prompt\"}"
  ensure (containsSubstr trueBody "\"stream\":true")
    "responses stream true: missing stream true control"
  let _ ← expectAccepted "responses stream true" trueBody "gpt-syn-responses" .stream

  let arrayBody :=
    "{\"model\":\"gpt-syn-responses-array\",\"input\":[{\"role\":\"user\",\"content\":\"synthetic responses array prompt\"}]}"
  ensure (containsSubstr arrayBody "\"input\":[{\"role\":\"user\"")
    "responses array input: missing array input control"
  let _ ← expectAccepted "responses array input" arrayBody "gpt-syn-responses-array" .finite

  let inertMarker := "synthetic-responses-inert-marker"
  let inertBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic responses inert field\",\"temperature\":0.25,\"synthetic_extension\":{\"note\":\"synthetic-responses-inert-marker\"}}"
  ensure (containsSubstr inertBody inertMarker)
    "responses inert extensions: raw body lacks marker control"
  let inertSummary ← expectAccepted "responses inert extensions" inertBody "gpt-syn-responses" .finite
  let inertRendered := s!"{repr inertSummary}"
  ensure (!containsSubstr inertRendered inertMarker)
    "responses inert extensions: summary rendering exposes inert marker"

  let trailingBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic responses trailing\"} \t\r\n"
  ensure (trailingBody.endsWith " \t\r\n")
    "responses trailing whitespace: body lacks expected trailing bytes control"
  let _ ← expectAccepted "responses trailing whitespace" trailingBody "gpt-syn-responses" .finite

  -- Fixture request.json admitted through the repository-root locator with exact byte count.
  let root ← findRepoRoot (← IO.currentDir) 16
  let fixtureBytes ← readFixtureBytes root "request.json"
  let fixtureText ←
    match String.fromUTF8? fixtureBytes with
    | some text => pure text
    | none => throw <| IO.userError "openai_responses/request.json: fixture is not valid UTF-8"
  ensure (containsSubstr fixtureText "\"model\":\"gpt-syn-responses\"")
    "responses fixture: missing model control"
  ensure (containsSubstr fixtureText "\"stream\":true")
    "responses fixture: missing stream true control"
  let fixtureSummary ← expectAcceptedBytes "responses fixture request.json"
    fixtureBytes "gpt-syn-responses" .stream
  ensure (fixtureSummary.bodyBytesCount == fixtureBytes.size)
    s!"responses fixture: bodyBytesCount {fixtureSummary.bodyBytesCount}, expected {fixtureBytes.size}"

  -- Strict JSON and structural refusals.
  let invalidJsonBody := "{\"model\":\"gpt-syn-responses\",\"input\":"
  expectResponsesRefusal "responses invalid JSON" invalidJsonBody .invalidJson none
  let trailingValueBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic responses prompt\"} {}"
  ensure (containsSubstr trailingValueBody "} {}")
    "responses trailing value: missing trailing value control"
  expectResponsesRefusal "responses trailing value" trailingValueBody .invalidJson none
  let nonObjectBody :=
    "[{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic responses prompt\"}]"
  ensure (nonObjectBody.startsWith "[")
    "responses non-object root: missing array root control"
  expectResponsesRefusal "responses non-object root" nonObjectBody .invalidBody none

  let duplicateBody :=
    "{\"model\":\"gpt-syn-responses\",\"model\":\"gpt-syn-other\",\"input\":\"synthetic responses prompt\"}"
  expectResponsesRefusal "responses duplicate key" duplicateBody .duplicateJsonKey none

  let escapedDuplicateBody :=
    "{\"model\":\"gpt-syn-responses\",\"\\u006dodel\":\"gpt-syn-other\",\"input\":\"synthetic responses prompt\"}"
  ensure (containsSubstr escapedDuplicateBody "\\u006dodel")
    "responses escaped duplicate: missing escaped key spelling control"
  ensure (containsSubstr escapedDuplicateBody "\"model\"")
    "responses escaped duplicate: missing plain model key control"
  expectResponsesRefusal "responses escaped duplicate key" escapedDuplicateBody .duplicateJsonKey none

  let missingModelBody := "{\"input\":\"synthetic responses prompt\"}"
  ensure (!containsSubstr missingModelBody "\"model\"")
    "responses missing model: control body unexpectedly contains model"
  expectResponsesRefusal "responses missing model" missingModelBody .invalidModel none

  let emptyModelBody := "{\"model\":\"\",\"input\":\"synthetic responses prompt\"}"
  ensure (containsSubstr emptyModelBody "\"model\":\"\"")
    "responses empty model: missing empty model control"
  expectResponsesRefusal "responses empty model" emptyModelBody .invalidModel none

  let numericModelBody := "{\"model\":123,\"input\":\"synthetic responses prompt\"}"
  ensure (containsSubstr numericModelBody "\"model\":123")
    "responses numeric model: missing numeric model control"
  expectResponsesRefusal "responses numeric model" numericModelBody .invalidModel none

  let nullModelBody := "{\"model\":null,\"input\":\"synthetic responses prompt\"}"
  ensure (containsSubstr nullModelBody "\"model\":null")
    "responses null model: missing null model control"
  expectResponsesRefusal "responses null model" nullModelBody .invalidModel none

  -- Input refusals: missing, empty string, empty array, non-array object, number and null.
  let missingInputBody := "{\"model\":\"gpt-syn-responses\"}"
  ensure (!containsSubstr missingInputBody "\"input\"")
    "responses missing input: control body unexpectedly contains input"
  expectResponsesRefusal "responses missing input" missingInputBody
    .invalidParameter (some "input")

  let emptyStringInputBody := "{\"model\":\"gpt-syn-responses\",\"input\":\"\"}"
  ensure (containsSubstr emptyStringInputBody "\"input\":\"\"")
    "responses empty string input: missing empty string input control"
  expectResponsesRefusal "responses empty string input" emptyStringInputBody
    .invalidParameter (some "input")

  let emptyArrayInputBody := "{\"model\":\"gpt-syn-responses\",\"input\":[]}"
  ensure (containsSubstr emptyArrayInputBody "\"input\":[]")
    "responses empty array input: missing empty array input control"
  expectResponsesRefusal "responses empty array input" emptyArrayInputBody
    .invalidParameter (some "input")

  let objectInputBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":{\"role\":\"user\"}}"
  ensure (containsSubstr objectInputBody "\"input\":{\"role\":\"user\"}")
    "responses object input: missing object input control"
  expectResponsesRefusal "responses object input" objectInputBody
    .invalidParameter (some "input")

  let numericInputBody := "{\"model\":\"gpt-syn-responses\",\"input\":7}"
  ensure (containsSubstr numericInputBody "\"input\":7")
    "responses numeric input: missing numeric input control"
  expectResponsesRefusal "responses numeric input" numericInputBody
    .invalidParameter (some "input")

  let nullInputBody := "{\"model\":\"gpt-syn-responses\",\"input\":null}"
  ensure (containsSubstr nullInputBody "\"input\":null")
    "responses null input: missing null input control"
  expectResponsesRefusal "responses null input" nullInputBody
    .invalidParameter (some "input")

  -- Non-boolean stream refusals: string, number, null, array and object.
  let stringStreamBody :=
    "{\"model\":\"gpt-syn-responses\",\"stream\":\"true\",\"input\":\"synthetic responses prompt\"}"
  ensure (containsSubstr stringStreamBody "\"stream\":\"true\"")
    "responses string stream: missing string stream control"
  expectResponsesRefusal "responses string stream" stringStreamBody
    .invalidParameter (some "stream")

  let numericStreamBody :=
    "{\"model\":\"gpt-syn-responses\",\"stream\":1,\"input\":\"synthetic responses prompt\"}"
  ensure (containsSubstr numericStreamBody "\"stream\":1")
    "responses numeric stream: missing numeric stream control"
  expectResponsesRefusal "responses numeric stream" numericStreamBody
    .invalidParameter (some "stream")

  let nullStreamBody :=
    "{\"model\":\"gpt-syn-responses\",\"stream\":null,\"input\":\"synthetic responses prompt\"}"
  ensure (containsSubstr nullStreamBody "\"stream\":null")
    "responses null stream: missing null stream control"
  expectResponsesRefusal "responses null stream" nullStreamBody
    .invalidParameter (some "stream")

  let arrayStreamBody :=
    "{\"model\":\"gpt-syn-responses\",\"stream\":[],\"input\":\"synthetic responses prompt\"}"
  ensure (containsSubstr arrayStreamBody "\"stream\":[]")
    "responses array stream: missing array stream control"
  expectResponsesRefusal "responses array stream" arrayStreamBody
    .invalidParameter (some "stream")

  let objectStreamBody :=
    "{\"model\":\"gpt-syn-responses\",\"stream\":{},\"input\":\"synthetic responses prompt\"}"
  ensure (containsSubstr objectStreamBody "\"stream\":{}")
    "responses object stream: missing object stream control"
  expectResponsesRefusal "responses object stream" objectStreamBody
    .invalidParameter (some "stream")

  -- Routing/authority override fields, including an escaped key spelling.
  let routingBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic responses prompt\",\"base_url\":\"synthetic-route-marker\"}"
  ensure (containsSubstr routingBody "\"base_url\"")
    "responses routing override: missing base_url control"
  expectResponsesRefusal "responses routing override base_url" routingBody
    .routingOverrideForbidden (some "base_url")

  let escapedRoutingBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic responses prompt\",\"\\u0062ase_url\":\"synthetic-route-marker\"}"
  ensure (containsSubstr escapedRoutingBody "\\u0062ase_url")
    "responses escaped routing override: missing escaped spelling control"
  ensure (!containsSubstr escapedRoutingBody "\"base_url\"")
    "responses escaped routing override: control unexpectedly contains plain key"
  expectResponsesRefusal "responses escaped routing override" escapedRoutingBody
    .routingOverrideForbidden (some "base_url")

  let headersBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic responses prompt\",\"headers\":{}}"
  ensure (containsSubstr headersBody "\"headers\"")
    "responses routing override headers: missing headers control"
  expectResponsesRefusal "responses routing override headers" headersBody
    .routingOverrideForbidden (some "headers")

  -- Privileged mode fields, including an escaped key spelling.
  let webSearchBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic responses prompt\",\"web_search\":true}"
  ensure (containsSubstr webSearchBody "\"web_search\"")
    "responses privileged mode: missing web_search control"
  expectResponsesRefusal "responses privileged web_search" webSearchBody
    .unsupportedMode (some "web_search")

  let escapedWebSearchBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic responses prompt\",\"\\u0077eb_search\":true}"
  ensure (containsSubstr escapedWebSearchBody "\\u0077eb_search")
    "responses escaped privileged mode: missing escaped spelling control"
  ensure (!containsSubstr escapedWebSearchBody "\"web_search\"")
    "responses escaped privileged mode: control unexpectedly contains plain key"
  expectResponsesRefusal "responses escaped privileged mode" escapedWebSearchBody
    .unsupportedMode (some "web_search")

  let storeBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic responses prompt\",\"store\":true}"
  ensure (containsSubstr storeBody "\"store\"")
    "responses privileged mode store: missing store control"
  expectResponsesRefusal "responses privileged store" storeBody
    .unsupportedMode (some "store")

  -- Native headers are refused before body parsing.
  let headerRes ← admitString "openai" .responses "not json"
    [("X-Synthetic-Header", "synthetic-value")]
  expectRefusal "responses native headers" headerRes .unsupportedHeader none

  -- Over-limit body is refused before JSON parsing.
  let overLimitLimits := { RequestLimits.default with maxBodyBytes := 8 }
  let overLimitBody := "not json!"
  ensure (overLimitLimits.exceedsBodyBytes overLimitBody.toUTF8.size)
    "responses over-limit body: body size does not exceed the test bound"
  let overLimitRes ← admitString "openai" .responses overLimitBody [] overLimitLimits
  expectRefusal "responses over-limit body" overLimitRes .requestTooLarge none

  -- Providers other than deepseek and openai are refused before JSON parsing. The refusal
  -- detector control matches an actually refused provider.
  let otherRes ← admitString "other" .responses "not json"
  match otherRes with
  | .error error =>
      ensure (error.code == .unsupportedParameter && error.param == some "provider")
        "refusal detector control: refused provider did not yield unsupported provider"
      expectRefusal "refusal detector control" otherRes .unsupportedParameter (some "provider")
  | .ok _ =>
      throw <| IO.userError "refusal detector control: expected refused provider, got ok"
  for providerName in ["azure", "other"] do
    let res ← admitString providerName .responses "not json"
    expectRefusal s!"unsupported provider {providerName}" res
      .unsupportedParameter (some "provider")
  let anthropicRes ← admitString "anthropic" .responses "not json"
  expectRefusal "anthropic responses unsupported operation" anthropicRes
    .unsupportedParameter (some "operation")

  -- Unsupported operations are refused before parsing.
  let messagesRes ← admitString "openai" .messages "not json"
  expectRefusal "openai messages unsupported operation" messagesRes
    .unsupportedParameter (some "operation")
  let deepseekResponsesRes ← admitString "deepseek" .responses "{}"
  expectRefusal "deepseek responses unsupported operation" deepseekResponsesRes
    .unsupportedParameter (some "operation")

  IO.println "C18a: PASS"
