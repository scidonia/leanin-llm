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
  if ← System.FilePath.isDir (start / "tests" / "fixtures" / "providers") then
    pure start
  else
    match start.parent with
    | some parent =>
        if fuel == 0 then
          throw <| IO.userError s!"could not locate repository root from {start.toString}"
        else findRepoRoot parent (fuel - 1)
    | none =>
        throw <| IO.userError s!"could not locate repository root from {start.toString}"

def readFixtureBytes (root : System.FilePath) (group name : String) : IO ByteArray := do
  let path := root / "tests" / "fixtures" / "providers" / group / name
  let bytes ← IO.FS.readBinFile path
  ensure (!bytes.isEmpty) s!"{group}/{name}: fixture is empty"
  match String.fromUTF8? bytes with
  | some _ => pure bytes
  | none => throw <| IO.userError s!"{group}/{name}: fixture is not valid UTF-8"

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

def expectAcceptedBytes (name providerName : String) (operation : Operation)
    (bytes : ByteArray) (model : String) (mode : Mode) :
    IO Llm.Request.RequestSummary := do
  let provider ← expectOk s!"{name}: provider {providerName}" (ProviderId.ofString providerName)
  match Llm.Request.admit RequestLimits.default {
      provider := provider
      operation := operation
      body := bytes
      nativeHeaders := []
    } with
  | .error error =>
      throw <| IO.userError
        s!"{name}: expected admitted summary, got {error.code.wireName} param {repr error.param}"
  | .ok request =>
      let summary := Llm.Request.summary request
      ensure (summary.provider == provider)
        s!"{name}: summary provider differs from {providerName}"
      ensure (ProviderId.value summary.provider == providerName)
        s!"{name}: summary provider wire name {ProviderId.value summary.provider}, expected {providerName}"
      ensure (summary.operation == operation)
        s!"{name}: summary operation {repr summary.operation}, expected {repr operation}"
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
  expectAcceptedBytes name "anthropic" .messages body.toUTF8 model mode

def expectAnthropicRefusal (name body : String) (code : ErrorCode)
    (param : Option String) : IO Unit := do
  let res ← admitString "anthropic" .messages body
  expectRefusal name res code param

def main : IO Unit := do
  -- Accepted Anthropic Messages shapes: omitted, false and true stream, multi-digit
  -- max_tokens, inert extensions with UTF-8 and markers, trailing whitespace, escaped
  -- selector keys and the checked-in request.json fixture. Summary bodyBytesCount equals
  -- the input UTF-8 byte count and native bytes stay unchanged.
  let omittedBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic anthropic messages prompt\"}]}"
  let _ ← expectAccepted "anthropic omitted stream" omittedBody "claude-syn-messages" .finite

  let falseBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic anthropic finite prompt\"}]}"
  ensure (containsSubstr falseBody "\"stream\":false")
    "anthropic stream false: missing stream false control"
  let _ ← expectAccepted "anthropic stream false" falseBody "claude-syn-messages" .finite

  let trueBody :=
    "{\"stream\":true,\"model\":\"claude-syn-stream\",\"max_tokens\":1,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic anthropic stream prompt\"}]}"
  ensure (containsSubstr trueBody "\"stream\":true")
    "anthropic stream true: missing stream true control"
  let _ ← expectAccepted "anthropic stream true" trueBody "claude-syn-stream" .stream

  let maxTokensBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":1024,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic anthropic max tokens prompt\"}]}"
  ensure (containsSubstr maxTokensBody "\"max_tokens\":1024")
    "anthropic multi-digit max_tokens: missing max_tokens control"
  let _ ← expectAccepted "anthropic multi-digit max_tokens" maxTokensBody
    "claude-syn-messages" .finite

  let inertMarker := "synthetic-anthropic-inert-marker"
  let inertUtf8 := "héllo-😀"
  let inertBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":[{\"role\":\"user\",\"content\":\"héllo-😀\"}],\"temperature\":0.25,\"top_p\":0.9,\"top_k\":4,\"system\":\"synthetic system\",\"stop_sequences\":[\"STOP\"],\"tool_choice\":{\"type\":\"auto\"},\"tools\":[],\"metadata\":{\"note\":\"synthetic-anthropic-inert-marker\"},\"extra_extension\":{\"note\":\"héllo-😀 synthetic-anthropic-inert-marker\"}}"
  ensure (containsSubstr inertBody inertMarker)
    "anthropic inert extensions: raw body lacks marker control"
  ensure (containsSubstr inertBody inertUtf8)
    "anthropic inert extensions: raw body lacks UTF-8 control"
  let inertSummary ← expectAccepted "anthropic inert extensions" inertBody
    "claude-syn-messages" .finite
  let inertRendered := s!"{repr inertSummary}"
  ensure (!containsSubstr inertRendered inertMarker)
    "anthropic inert extensions: summary rendering exposes inert marker"
  ensure (!containsSubstr inertRendered inertUtf8)
    "anthropic inert extensions: summary rendering exposes UTF-8 payload"

  let trailingBody := omittedBody ++ " \t\r\n"
  ensure (trailingBody.endsWith " \t\r\n")
    "anthropic trailing whitespace: body lacks expected trailing bytes control"
  let _ ← expectAccepted "anthropic trailing whitespace" trailingBody
    "claude-syn-messages" .finite

  let escapedSelectorsBody :=
    "{\"\\u006dodel\":\"claude-syn-escaped\",\"\\u006dax_tokens\":16,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic anthropic escaped selectors\"}]}"
  ensure (containsSubstr escapedSelectorsBody "\\u006dodel")
    "anthropic escaped selector keys: missing model escape control"
  ensure (containsSubstr escapedSelectorsBody "\\u006dax_tokens")
    "anthropic escaped selector keys: missing max_tokens escape control"
  let _ ← expectAccepted "anthropic escaped selector keys" escapedSelectorsBody
    "claude-syn-escaped" .finite

  let root ← findRepoRoot (← IO.currentDir) 16
  let fixtureBytes ← readFixtureBytes root "anthropic_messages" "request.json"
  let fixtureText ←
    match String.fromUTF8? fixtureBytes with
    | some text => pure text
    | none => throw <| IO.userError "anthropic_messages/request.json: fixture is not valid UTF-8"
  ensure (containsSubstr fixtureText "\"model\":\"claude-syn-messages\"")
    "anthropic fixture: missing model control"
  ensure (containsSubstr fixtureText "\"stream\":true")
    "anthropic fixture: missing stream true control"
  let fixtureSummary ← expectAcceptedBytes "anthropic fixture request.json" "anthropic"
    .messages fixtureBytes "claude-syn-messages" .stream
  ensure (fixtureSummary.bodyBytesCount == fixtureBytes.size)
    s!"anthropic fixture: bodyBytesCount {fixtureSummary.bodyBytesCount}, expected {fixtureBytes.size}"

  -- Strict JSON and structural refusals.
  expectAnthropicRefusal "anthropic invalid json" "{" .invalidJson none
  let trailingValueBody := omittedBody ++ " {}"
  ensure (containsSubstr trailingValueBody "} {}")
    "anthropic trailing value: missing trailing value control"
  expectAnthropicRefusal "anthropic trailing value" trailingValueBody .invalidJson none
  expectAnthropicRefusal "anthropic non-object root" "[]" .invalidBody none

  let duplicateBody :=
    "{\"model\":\"claude-syn-messages\",\"\\u006dodel\":\"claude-syn-other\",\"max_tokens\":16,\"messages\":[{}]}"
  ensure (containsSubstr duplicateBody "\\u006dodel")
    "anthropic duplicate key: missing escaped duplicate spelling control"
  ensure (containsSubstr duplicateBody "\"model\"")
    "anthropic duplicate key: missing plain model key control"
  expectAnthropicRefusal "anthropic duplicate key" duplicateBody .duplicateJsonKey none

  let duplicateNestedBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":[{\"role\":\"user\",\"role\":\"assistant\"}]}"
  ensure (containsSubstr duplicateNestedBody "\"role\":\"user\",\"role\":\"assistant\"")
    "anthropic duplicate nested key: missing duplicate role control"
  expectAnthropicRefusal "anthropic duplicate nested key" duplicateNestedBody
    .duplicateJsonKey none

  -- Model refusals: missing, empty, numeric, boolean, null, array and object.
  let missingModelBody := "{\"max_tokens\":16,\"messages\":[{}]}"
  ensure (!containsSubstr missingModelBody "\"model\"")
    "anthropic missing model: control body unexpectedly contains model"
  expectAnthropicRefusal "anthropic missing model" missingModelBody .invalidModel none

  let emptyModelBody := "{\"model\":\"\",\"max_tokens\":16,\"messages\":[{}]}"
  ensure (containsSubstr emptyModelBody "\"model\":\"\"")
    "anthropic empty model: missing empty model control"
  expectAnthropicRefusal "anthropic empty model" emptyModelBody .invalidModel none

  let numericModelBody := "{\"model\":1,\"max_tokens\":16,\"messages\":[{}]}"
  ensure (containsSubstr numericModelBody "\"model\":1")
    "anthropic numeric model: missing numeric model control"
  expectAnthropicRefusal "anthropic numeric model" numericModelBody .invalidModel none

  let boolModelBody := "{\"model\":true,\"max_tokens\":16,\"messages\":[{}]}"
  ensure (containsSubstr boolModelBody "\"model\":true")
    "anthropic bool model: missing bool model control"
  expectAnthropicRefusal "anthropic bool model" boolModelBody .invalidModel none

  let nullModelBody := "{\"model\":null,\"max_tokens\":16,\"messages\":[{}]}"
  ensure (containsSubstr nullModelBody "\"model\":null")
    "anthropic null model: missing null model control"
  expectAnthropicRefusal "anthropic null model" nullModelBody .invalidModel none

  let arrayModelBody := "{\"model\":[],\"max_tokens\":16,\"messages\":[{}]}"
  ensure (containsSubstr arrayModelBody "\"model\":[]")
    "anthropic array model: missing array model control"
  expectAnthropicRefusal "anthropic array model" arrayModelBody .invalidModel none

  let objectModelBody := "{\"model\":{},\"max_tokens\":16,\"messages\":[{}]}"
  ensure (containsSubstr objectModelBody "\"model\":{}")
    "anthropic object model: missing object model control"
  expectAnthropicRefusal "anthropic object model" objectModelBody .invalidModel none

  -- Non-boolean stream refusals: string, number, null, array and object.
  let stringStreamBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"stream\":\"true\",\"messages\":[{}]}"
  ensure (containsSubstr stringStreamBody "\"stream\":\"true\"")
    "anthropic invalid stream string: missing string stream control"
  expectAnthropicRefusal "anthropic invalid stream string" stringStreamBody
    .invalidParameter (some "stream")

  let numberStreamBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"stream\":1,\"messages\":[{}]}"
  ensure (containsSubstr numberStreamBody "\"stream\":1")
    "anthropic invalid stream number: missing number stream control"
  expectAnthropicRefusal "anthropic invalid stream number" numberStreamBody
    .invalidParameter (some "stream")

  let nullStreamBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"stream\":null,\"messages\":[{}]}"
  ensure (containsSubstr nullStreamBody "\"stream\":null")
    "anthropic invalid stream null: missing null stream control"
  expectAnthropicRefusal "anthropic invalid stream null" nullStreamBody
    .invalidParameter (some "stream")

  let arrayStreamBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"stream\":[],\"messages\":[{}]}"
  ensure (containsSubstr arrayStreamBody "\"stream\":[]")
    "anthropic invalid stream array: missing array stream control"
  expectAnthropicRefusal "anthropic invalid stream array" arrayStreamBody
    .invalidParameter (some "stream")

  let objectStreamBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"stream\":{},\"messages\":[{}]}"
  ensure (containsSubstr objectStreamBody "\"stream\":{}")
    "anthropic invalid stream object: missing object stream control"
  expectAnthropicRefusal "anthropic invalid stream object" objectStreamBody
    .invalidParameter (some "stream")

  -- Messages refusals: missing, empty, object, string, number, boolean and null.
  let missingMessagesBody := "{\"model\":\"claude-syn-messages\",\"max_tokens\":16}"
  ensure (!containsSubstr missingMessagesBody "\"messages\"")
    "anthropic missing messages: control body unexpectedly contains messages"
  expectAnthropicRefusal "anthropic missing messages" missingMessagesBody
    .invalidMessages none

  let emptyMessagesBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":[]}"
  ensure (containsSubstr emptyMessagesBody "\"messages\":[]")
    "anthropic empty messages: missing empty array control"
  expectAnthropicRefusal "anthropic empty messages" emptyMessagesBody .invalidMessages none

  let objectMessagesBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":{}}"
  ensure (containsSubstr objectMessagesBody "\"messages\":{}")
    "anthropic object messages: missing object messages control"
  expectAnthropicRefusal "anthropic object messages" objectMessagesBody .invalidMessages none

  let stringMessagesBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":\"hi\"}"
  ensure (containsSubstr stringMessagesBody "\"messages\":\"hi\"")
    "anthropic string messages: missing string messages control"
  expectAnthropicRefusal "anthropic string messages" stringMessagesBody .invalidMessages none

  let numberMessagesBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":1}"
  ensure (containsSubstr numberMessagesBody "\"messages\":1")
    "anthropic number messages: missing number messages control"
  expectAnthropicRefusal "anthropic number messages" numberMessagesBody .invalidMessages none

  let boolMessagesBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":true}"
  ensure (containsSubstr boolMessagesBody "\"messages\":true")
    "anthropic bool messages: missing bool messages control"
  expectAnthropicRefusal "anthropic bool messages" boolMessagesBody .invalidMessages none

  let nullMessagesBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":null}"
  ensure (containsSubstr nullMessagesBody "\"messages\":null")
    "anthropic null messages: missing null messages control"
  expectAnthropicRefusal "anthropic null messages" nullMessagesBody .invalidMessages none

  -- max_tokens refusals: missing, zero, negative, fraction, exponent, string, booleans,
  -- null, array and object.
  let missingMaxTokensBody :=
    "{\"model\":\"claude-syn-messages\",\"messages\":[{}]}"
  ensure (!containsSubstr missingMaxTokensBody "\"max_tokens\"")
    "anthropic missing max_tokens: control body unexpectedly contains max_tokens"
  expectAnthropicRefusal "anthropic missing max_tokens" missingMaxTokensBody
    .invalidParameter (some "max_tokens")

  let zeroMaxTokensBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":0,\"messages\":[{}]}"
  ensure (containsSubstr zeroMaxTokensBody "\"max_tokens\":0")
    "anthropic max_tokens zero: missing zero control"
  expectAnthropicRefusal "anthropic max_tokens zero" zeroMaxTokensBody
    .invalidParameter (some "max_tokens")

  let negativeMaxTokensBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":-1,\"messages\":[{}]}"
  ensure (containsSubstr negativeMaxTokensBody "\"max_tokens\":-1")
    "anthropic max_tokens negative: missing negative control"
  expectAnthropicRefusal "anthropic max_tokens negative" negativeMaxTokensBody
    .invalidParameter (some "max_tokens")

  let fractionMaxTokensBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":1.5,\"messages\":[{}]}"
  ensure (containsSubstr fractionMaxTokensBody "\"max_tokens\":1.5")
    "anthropic max_tokens fraction: missing fraction control"
  expectAnthropicRefusal "anthropic max_tokens fraction" fractionMaxTokensBody
    .invalidParameter (some "max_tokens")

  let exponentMaxTokensBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":1e2,\"messages\":[{}]}"
  ensure (containsSubstr exponentMaxTokensBody "\"max_tokens\":1e2")
    "anthropic max_tokens exponent: missing exponent control"
  expectAnthropicRefusal "anthropic max_tokens exponent" exponentMaxTokensBody
    .invalidParameter (some "max_tokens")

  let stringMaxTokensBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":\"16\",\"messages\":[{}]}"
  ensure (containsSubstr stringMaxTokensBody "\"max_tokens\":\"16\"")
    "anthropic max_tokens string: missing string control"
  expectAnthropicRefusal "anthropic max_tokens string" stringMaxTokensBody
    .invalidParameter (some "max_tokens")

  let trueMaxTokensBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":true,\"messages\":[{}]}"
  ensure (containsSubstr trueMaxTokensBody "\"max_tokens\":true")
    "anthropic max_tokens bool true: missing bool true control"
  expectAnthropicRefusal "anthropic max_tokens bool true" trueMaxTokensBody
    .invalidParameter (some "max_tokens")

  let falseMaxTokensBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":false,\"messages\":[{}]}"
  ensure (containsSubstr falseMaxTokensBody "\"max_tokens\":false")
    "anthropic max_tokens bool false: missing bool false control"
  expectAnthropicRefusal "anthropic max_tokens bool false" falseMaxTokensBody
    .invalidParameter (some "max_tokens")

  let nullMaxTokensBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":null,\"messages\":[{}]}"
  ensure (containsSubstr nullMaxTokensBody "\"max_tokens\":null")
    "anthropic max_tokens null: missing null control"
  expectAnthropicRefusal "anthropic max_tokens null" nullMaxTokensBody
    .invalidParameter (some "max_tokens")

  let arrayMaxTokensBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":[],\"messages\":[{}]}"
  ensure (containsSubstr arrayMaxTokensBody "\"max_tokens\":[]")
    "anthropic max_tokens array: missing array control"
  expectAnthropicRefusal "anthropic max_tokens array" arrayMaxTokensBody
    .invalidParameter (some "max_tokens")

  let objectMaxTokensBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":{},\"messages\":[{}]}"
  ensure (containsSubstr objectMaxTokensBody "\"max_tokens\":{}")
    "anthropic max_tokens object: missing object control"
  expectAnthropicRefusal "anthropic max_tokens object" objectMaxTokensBody
    .invalidParameter (some "max_tokens")

  -- Routing/authority override fields in the exact list order, with a first-match control and
  -- an escaped key spelling.
  let routingFields : List String := [
    "base_url", "api_base", "api_base_url", "endpoint", "host", "url", "uri", "authority",
    "target", "destination", "provider", "deployment", "upstream_model", "model_version",
    "credential", "api_key", "headers"
  ]
  for field in routingFields do
    let body :=
      "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":[{}],\"" ++
        field ++ "\":null}"
    ensure (containsSubstr body ("\"" ++ field ++ "\":null"))
      s!"anthropic routing override {field}: missing field control"
    expectAnthropicRefusal s!"anthropic routing override {field}" body
      .routingOverrideForbidden (some field)

  let routingOrderBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":[{}],\"api_key\":null,\"base_url\":null}"
  ensure (containsSubstr routingOrderBody "\"base_url\":null"
      && containsSubstr routingOrderBody "\"api_key\":null")
    "anthropic routing override order: missing both field controls"
  expectAnthropicRefusal "anthropic routing override order" routingOrderBody
    .routingOverrideForbidden (some "base_url")

  let escapedRoutingBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":[{}],\"\\u0062ase_url\":\"https://upstream.invalid\"}"
  ensure (containsSubstr escapedRoutingBody "\\u0062ase_url")
    "anthropic escaped routing override: missing escaped spelling control"
  ensure (!containsSubstr escapedRoutingBody "\"base_url\"")
    "anthropic escaped routing override: control unexpectedly contains plain key"
  expectAnthropicRefusal "anthropic escaped routing override" escapedRoutingBody
    .routingOverrideForbidden (some "base_url")

  -- Privileged/provider-hosted mode fields, with an escaped key spelling.
  let privilegedFields : List String := [
    "web_search", "web_search_options", "file_search", "store", "background", "batch",
    "async", "persistent"
  ]
  for field in privilegedFields do
    let body :=
      "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":[{}],\"" ++
        field ++ "\":true}"
    ensure (containsSubstr body ("\"" ++ field ++ "\":true"))
      s!"anthropic privileged mode {field}: missing field control"
    expectAnthropicRefusal s!"anthropic privileged mode {field}" body
      .unsupportedMode (some field)

  let escapedPrivilegedBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":[{}],\"\\u0073tore\":true}"
  ensure (containsSubstr escapedPrivilegedBody "\\u0073tore")
    "anthropic escaped privileged mode: missing escaped spelling control"
  ensure (!containsSubstr escapedPrivilegedBody "\"store\"")
    "anthropic escaped privileged mode: control unexpectedly contains plain key"
  expectAnthropicRefusal "anthropic escaped privileged mode" escapedPrivilegedBody
    .unsupportedMode (some "store")

  -- Native headers, over-limit bodies and unsupported operations are refused before JSON
  -- parsing; anthropic `.messages` reaches strict JSON parsing.
  let headerRes ← admitString "anthropic" .messages "not json"
    [("X-Synthetic-Header", "synthetic-value")]
  expectRefusal "anthropic native headers" headerRes .unsupportedHeader none

  let overLimitLimits := { RequestLimits.default with maxBodyBytes := 8 }
  let overLimitBody := "not json!"
  ensure (overLimitLimits.exceedsBodyBytes overLimitBody.toUTF8.size)
    "anthropic over-limit body: body size does not exceed the test bound"
  let overLimitRes ← admitString "anthropic" .messages overLimitBody [] overLimitLimits
  expectRefusal "anthropic over-limit body" overLimitRes .requestTooLarge none

  let chatRes ← admitString "anthropic" .chatCompletions "not json"
  expectRefusal "anthropic chatCompletions unsupported operation" chatRes
    .unsupportedParameter (some "operation")

  let responsesRes ← admitString "anthropic" .responses "not json"
  expectRefusal "anthropic responses unsupported operation" responsesRes
    .unsupportedParameter (some "operation")

  let messagesRes ← admitString "anthropic" .messages "not json"
  expectRefusal "anthropic messages reaches strict JSON parsing" messagesRes
    .invalidJson none

  -- Unknown-provider refusal with the affirmative detector control on the same detector.
  let otherRes ← admitString "other" .messages "not json"
  match otherRes with
  | .error error =>
      ensure (error.code == .unsupportedParameter && error.param == some "provider")
        "unknown provider refusal control: refused provider did not yield unsupported provider"
      expectRefusal "unknown provider refusal control" otherRes
        .unsupportedParameter (some "provider")
  | .ok _ =>
      throw <| IO.userError "unknown provider refusal control: expected refused provider, got ok"

  -- DeepSeek and OpenAI admission controls remain unchanged.
  let deepSeekBody :=
    "{\"model\":\"deepseek-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic deepseek admission prompt\"}]}"
  let deepSeekSummary ← expectAcceptedBytes "deepseek chatCompletions control" "deepseek"
    .chatCompletions deepSeekBody.toUTF8 "deepseek-chat" .finite
  ensure (deepSeekSummary.provider == ProviderId.deepSeek)
    "deepseek chatCompletions control: provider differs from deepSeek"

  let openaiChatBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai admission prompt\"}]}"
  let openaiChatSummary ← expectAcceptedBytes "openai chatCompletions control" "openai"
    .chatCompletions openaiChatBody.toUTF8 "gpt-syn-chat" .finite
  ensure (openaiChatSummary.provider == ProviderId.openAI)
    "openai chatCompletions control: provider differs from openAI"

  let openaiResponsesBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic prompt\"}"
  let openaiResponsesSummary ← expectAcceptedBytes "openai responses control" "openai"
    .responses openaiResponsesBody.toUTF8 "gpt-syn-responses" .finite
  ensure (openaiResponsesSummary.provider == ProviderId.openAI)
    "openai responses control: provider differs from openAI"

  let deepSeekMessagesRes ← admitString "deepseek" .messages "not json"
  expectRefusal "deepseek messages unsupported operation" deepSeekMessagesRes
    .unsupportedParameter (some "operation")

  let openaiMessagesRes ← admitString "openai" .messages "not json"
  expectRefusal "openai messages unsupported operation" openaiMessagesRes
    .unsupportedParameter (some "operation")

  let deepSeekResponsesRes ← admitString "deepseek" .responses "not json"
  expectRefusal "deepseek responses unsupported operation" deepSeekResponsesRes
    .unsupportedParameter (some "operation")

  let deepSeekRoutingBody :=
    "{\"model\":\"deepseek-chat\",\"messages\":[{}],\"base_url\":\"synthetic-route-marker\"}"
  ensure (containsSubstr deepSeekRoutingBody "\"base_url\"")
    "deepseek routing override control: missing base_url control"
  let deepSeekRoutingRes ← admitString "deepseek" .chatCompletions deepSeekRoutingBody
  expectRefusal "deepseek routing override control" deepSeekRoutingRes
    .routingOverrideForbidden (some "base_url")

  IO.println "C20a: PASS"
