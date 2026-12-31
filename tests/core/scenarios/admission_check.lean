import Llm

open Llm.Error
open Llm.Limits
open Llm.Deployment
open Llm.Request

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def hasSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def requireProvider (name : String) : IO ProviderId := do
  match ProviderId.ofString name with
  | .ok provider => pure provider
  | .error e => throw <| IO.userError s!"provider {name}: rejected as {e.code.wireName}"

def reqBytes (provider : ProviderId) (operation : Operation) (body : ByteArray)
    (headers : List (String × String) := []) : RequestInput :=
  { provider := provider, operation := operation, body := body, nativeHeaders := headers }

def req (provider : ProviderId) (operation : Operation) (body : String)
    (headers : List (String × String) := []) : RequestInput :=
  reqBytes provider operation body.toUTF8 headers

def admitDefault (body : String) : Except Error ValidatedRequest :=
  admit RequestLimits.default (req ProviderId.deepSeek .chatCompletions body)

def expectRefusal (name : String) (res : Except Error ValidatedRequest)
    (code : ErrorCode) (param : Option String := none) : IO Unit := do
  match res with
  | .ok _ => throw <| IO.userError s!"{name}: expected {code.wireName}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected {code.wireName}, got {e.code.wireName}"
      ensure (e.param == param)
        s!"{name}: expected param {repr param}, got {repr e.param}"

def expectAcceptedSummary (name : String) (body : String) : IO RequestSummary := do
  match admitDefault body with
  | .error e => throw <| IO.userError s!"{name}: expected ok, got {e.code.wireName}"
  | .ok request => pure (summary request)

def messageList : String :=
  "[{\"role\":\"user\",\"content\":\"hi\"}]"

def checkSummary (name : String) (s : RequestSummary) (model : String) (mode : Mode)
    (body : String) : IO Unit := do
  ensure (s.provider == ProviderId.deepSeek) s!"{name}: provider"
  ensure (s.operation == Operation.chatCompletions) s!"{name}: operation"
  ensure (s.requestedModel == model) s!"{name}: model got {s.requestedModel}"
  ensure (s.mode == mode) s!"{name}: mode"
  ensure (s.bodyBytesCount == body.toUTF8.size) s!"{name}: body byte count"
  ensure (s.nativeHeaderCount == 0) s!"{name}: native header count"

def main : IO Unit := do
  -- Provider validation and wire name.
  let deepSeek ← requireProvider "deepseek"
  ensure (deepSeek == ProviderId.deepSeek) "ofString deepseek equals constant"
  ensure (ProviderId.deepSeek.value == "deepseek") "deepSeek wire name"
  match ProviderId.ofString "" with
  | .ok _ => throw <| IO.userError "empty provider accepted"
  | .error e =>
      ensure (e.code == .invalidParameter) "empty provider code"
      ensure (e.param == some "provider") "empty provider param"
  match ProviderId.ofString "bad name" with
  | .ok _ => throw <| IO.userError "provider with space accepted"
  | .error e => ensure (e.code == .invalidParameter) "invalid provider code"

  -- Unknown provider and unsupported operation are refused before parsing.
  let unknown ← requireProvider "other"
  expectRefusal "unknown provider"
    (admit RequestLimits.default
      { provider := unknown, operation := .chatCompletions, body := "not json".toUTF8 })
    .unsupportedParameter (some "provider")
  for operation in [Operation.responses, Operation.messages] do
    expectRefusal "unsupported operation"
      (admit RequestLimits.default
        { provider := ProviderId.deepSeek, operation := operation,
          body := "{}".toUTF8 })
      .unsupportedParameter (some "operation")
    pure ()

  -- Caller native headers are refused before JSON parsing.
  expectRefusal "native headers"
    (admit RequestLimits.default
      (req ProviderId.deepSeek .chatCompletions "not json" [("x-test", "synthetic")]))
    .unsupportedHeader

  -- Body bound is enforced before JSON parsing.
  let smallLimits : RequestLimits := { RequestLimits.default with maxBodyBytes := 5 }
  expectRefusal "body limit before parse"
    (admit smallLimits
      (req ProviderId.deepSeek .chatCompletions "not json"))
    .requestTooLarge

  -- Strict JSON admission failures pass through.
  expectRefusal "invalid json" (admitDefault "{") .invalidJson
  expectRefusal "non-object root" (admitDefault "[]") .invalidBody
  expectRefusal "duplicate key"
    (admitDefault
      "{\"model\":\"deepseek-chat\",\"\\u006dodel\":\"deepseek-chat\",\"messages\":[{}]}")
    .duplicateJsonKey

  -- Model must be a present non-empty string.
  expectRefusal "missing model"
    (admitDefault ("{\"messages\":" ++ messageList ++ "}")) .invalidModel
  expectRefusal "empty model"
    (admitDefault ("{\"model\":\"\",\"messages\":" ++ messageList ++ "}")) .invalidModel
  expectRefusal "numeric model"
    (admitDefault ("{\"model\":1,\"messages\":" ++ messageList ++ "}")) .invalidModel
  expectRefusal "null model"
    (admitDefault ("{\"model\":null,\"messages\":" ++ messageList ++ "}")) .invalidModel

  -- Stream is optional: omitted or false is finite, true is stream, anything else is invalid.
  for badStream in ["\"true\"", "1", "null", "[]", "{}"] do
    expectRefusal ("invalid stream " ++ badStream)
      (admitDefault
        ("{\"model\":\"deepseek-chat\",\"messages\":" ++ messageList
          ++ ",\"stream\":" ++ badStream ++ "}"))
      .invalidParameter (some "stream")
    pure ()

  -- Messages must be a non-empty array.
  expectRefusal "missing messages"
    (admitDefault "{\"model\":\"deepseek-chat\"}") .invalidMessages
  expectRefusal "empty messages"
    (admitDefault "{\"model\":\"deepseek-chat\",\"messages\":[]}") .invalidMessages
  expectRefusal "non-array messages"
    (admitDefault "{\"model\":\"deepseek-chat\",\"messages\":{}}") .invalidMessages
  expectRefusal "string messages"
    (admitDefault "{\"model\":\"deepseek-chat\",\"messages\":\"hi\"}") .invalidMessages

  -- Routing/authority overrides are refused with the field name, including escaped keys.
  let routingFields : List String := [
    "base_url", "api_base", "api_base_url", "endpoint", "host", "url", "uri",
    "authority", "target", "destination", "provider", "deployment", "upstream_model",
    "model_version", "credential", "api_key", "headers"
  ]
  for field in routingFields do
    expectRefusal ("routing override " ++ field)
      (admitDefault
        ("{\"model\":\"deepseek-chat\",\"messages\":" ++ messageList
          ++ ",\"" ++ field ++ "\":null}"))
      .routingOverrideForbidden (some field)
    pure ()
  expectRefusal "escaped routing override"
    (admitDefault
      ("{\"model\":\"deepseek-chat\",\"messages\":" ++ messageList
        ++ ",\"\\u0062ase_url\":\"https://upstream.invalid\"}"))
    .routingOverrideForbidden (some "base_url")

  -- Privileged/provider-hosted modes are refused with the field name.
  let privilegedFields : List String := [
    "web_search", "web_search_options", "file_search", "store", "background",
    "batch", "async", "persistent"
  ]
  for field in privilegedFields do
    expectRefusal ("privileged mode " ++ field)
      (admitDefault
        ("{\"model\":\"deepseek-chat\",\"messages\":" ++ messageList
          ++ ",\"" ++ field ++ "\":true}"))
      .unsupportedMode (some field)
    pure ()
  expectRefusal "escaped privileged mode"
    (admitDefault
      ("{\"model\":\"deepseek-chat\",\"messages\":" ++ messageList
        ++ ",\"\\u0073tore\":true}"))
    .unsupportedMode (some "store")

  -- Accepted requests: omitted stream defaults to finite.
  let omittedBody := "{\"model\":\"deepseek-chat\",\"messages\":" ++ messageList ++ "}"
  let omittedSummary ← expectAcceptedSummary "omitted stream" omittedBody
  checkSummary "omitted stream" omittedSummary "deepseek-chat" .finite omittedBody

  -- Explicit stream false is finite, true is stream, with member order preserved.
  let falseBody :=
    "{\"messages\":" ++ messageList
      ++ ",\"model\":\"deepseek-chat\",\"stream\":false}"
  let falseSummary ← expectAcceptedSummary "stream false" falseBody
  checkSummary "stream false" falseSummary "deepseek-chat" .finite falseBody

  let trueBody :=
    "{\"stream\":true,\"model\":\"deepseek-reasoner\",\"messages\":" ++ messageList ++ "}"
  let trueSummary ← expectAcceptedSummary "stream true" trueBody
  checkSummary "stream true" trueSummary "deepseek-reasoner" .stream trueBody

  -- Unknown generation fields and extensions are inert, including UTF-8 content.
  let extensionBody :=
    "{\"model\":\"deepseek-chat\",\"temperature\":0.0,\"top_p\":1,\"max_tokens\":64," ++
    "\"tools\":[],\"extra_extension\":{\"note\":\"héllo-😀\",\"secret\":\"synthetic-payload-xyz\"}," ++
    "\"messages\":[{\"role\":\"user\",\"content\":\"héllo-😀\"}]}"
  let extensionSummary ← expectAcceptedSummary "inert extensions" extensionBody
  checkSummary "inert extensions" extensionSummary "deepseek-chat" .finite extensionBody
  ensure (!hasSubstr (reprStr extensionSummary) "synthetic-payload-xyz")
    "summary exposed payload"
  ensure (!hasSubstr (reprStr extensionSummary) "héllo-😀")
    "summary exposed extension payload"

  -- Legal trailing JSON whitespace is admitted and counted in the body byte count.
  let trailingBody :=
    "{\"model\":\"deepseek-chat\",\"messages\":" ++ messageList ++ "} \t\r\n"
  let trailingSummary ← expectAcceptedSummary "trailing whitespace" trailingBody
  checkSummary "trailing whitespace" trailingSummary "deepseek-chat" .finite trailingBody

  -- Escaped selector keys decode before matching.
  let escapedModelBody :=
    "{\"\\u006dodel\":\"deepseek-chat\",\"messages\":" ++ messageList ++ "}"
  let escapedModelSummary ← expectAcceptedSummary "escaped model key" escapedModelBody
  checkSummary "escaped model key" escapedModelSummary "deepseek-chat" .finite
    escapedModelBody

  -- The provider entry point forwards admission unchanged.
  match Llm.DeepSeek.admit RequestLimits.default
      (req ProviderId.deepSeek .chatCompletions omittedBody) with
  | .error e => throw <| IO.userError s!"deepseek entry point refused: {e.code.wireName}"
  | .ok request =>
      let s := summary request
      ensure (s.requestedModel == "deepseek-chat") "deepseek entry point model"
      ensure (s.mode == .finite) "deepseek entry point mode"
      ensure (s.bodyBytesCount == omittedBody.toUTF8.size) "deepseek entry point size"

  IO.println "admission_check: PASS"
