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

def requireProvider (name : String) : IO ProviderId := do
  match ProviderId.ofString name with
  | .ok provider => pure provider
  | .error e => throw <| IO.userError s!"provider {name}: rejected as {e.code.wireName}"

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
  let bytes ← IO.FS.readBinFile (root / "tests" / "fixtures" / "providers" / group / name)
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

def reqBytes (provider : ProviderId) (operation : Operation) (body : ByteArray)
    (headers : List (String × String) := []) : RequestInput :=
  { provider := provider, operation := operation, body := body, nativeHeaders := headers }

def req (provider : ProviderId) (operation : Operation) (body : String)
    (headers : List (String × String) := []) : RequestInput :=
  reqBytes provider operation body.toUTF8 headers

def messageList : String :=
  "[{\"role\":\"user\",\"content\":\"synthetic anthropic messages prompt\"}]"

def anthropicBodyWith (extra : String) (model : String := "claude-syn-messages") : String :=
  "{\"model\":\"" ++ model ++ "\",\"max_tokens\":16,\"messages\":" ++ messageList
    ++ extra ++ "}"

def checkSummary (name : String) (s : RequestSummary) (provider : ProviderId)
    (operation : Operation) (model : String) (mode : Mode) (body : ByteArray) : IO Unit := do
  ensure (s.provider == provider) s!"{name}: provider"
  ensure (s.operation == operation) s!"{name}: operation"
  ensure (s.requestedModel == model) s!"{name}: model got {s.requestedModel}"
  ensure (s.mode == mode) s!"{name}: mode got {repr s.mode}"
  ensure (s.bodyBytesCount == body.size)
    s!"{name}: body byte count {s.bodyBytesCount}, expected {body.size}"
  ensure (s.nativeHeaderCount == 0) s!"{name}: native header count"

def main : IO Unit := do
  let root ← findRepoRoot (← IO.currentDir) 16
  let anthropic ← requireProvider "anthropic"
  ensure (anthropic == ProviderId.anthropic) "anthropic provider equals constant"
  ensure (ProviderId.value anthropic == "anthropic") "anthropic wire name"

  let admitAnthropic (body : String) : Except Error ValidatedRequest :=
    admit RequestLimits.default (req anthropic .messages body)
  let expectAccepted (name : String) (body : String) (model : String) (mode : Mode) :
      IO RequestSummary := do
    let admitted ← expectOk name (admitAnthropic body)
    let s := summary admitted
    checkSummary name s anthropic .messages model mode body.toUTF8
    pure s
  let expectRefused (name : String) (res : Except Error ValidatedRequest)
      (code : ErrorCode) (param : Option String := none) : IO Unit :=
    expectRefusal name res code param

  -- Unsupported operations are refused before JSON parsing.
  for operation in [Operation.chatCompletions, Operation.responses] do
    expectRefused s!"anthropic unsupported operation {repr operation}"
      (admit RequestLimits.default
        (req anthropic operation "not json"))
      .unsupportedParameter (some "operation")
    pure ()

  -- Native caller headers are refused before parsing.
  expectRefused "anthropic native headers"
    (admit RequestLimits.default
      (req anthropic .messages "not json" [("x-test", "synthetic")]))
    .unsupportedHeader

  -- Body bound is enforced before JSON parsing.
  let smallLimits : RequestLimits := { RequestLimits.default with maxBodyBytes := 5 }
  expectRefused "anthropic body limit before parse"
    (admit smallLimits (req anthropic .messages "not json"))
    .requestTooLarge

  -- Strict JSON admission failures pass through.
  expectRefused "anthropic invalid json" (admitAnthropic "{") .invalidJson
  expectRefused "anthropic trailing JSON value"
    (admitAnthropic (anthropicBodyWith "" ++ " {}")) .invalidJson
  expectRefused "anthropic non-object root" (admitAnthropic "[]") .invalidBody
  expectRefused "anthropic duplicate key"
    (admitAnthropic
      ("{\"model\":\"claude-syn-messages\",\"\\u006dodel\":\"claude-syn-messages\"," ++
        "\"max_tokens\":16,\"messages\":" ++ messageList ++ "}"))
    .duplicateJsonKey
  expectRefused "anthropic duplicate nested key"
    (admitAnthropic
      ("{\"model\":\"claude-syn-messages\",\"max_tokens\":16," ++
        "\"messages\":[{\"role\":\"user\",\"role\":\"assistant\"}]}"))
    .duplicateJsonKey

  -- Model must be a present non-empty string.
  expectRefused "missing model"
    (admitAnthropic ("{\"max_tokens\":16,\"messages\":" ++ messageList ++ "}")) .invalidModel
  expectRefused "empty model"
    (admitAnthropic (anthropicBodyWith "" "")) .invalidModel
  expectRefused "numeric model"
    (admitAnthropic
      ("{\"model\":1,\"max_tokens\":16,\"messages\":" ++ messageList ++ "}")) .invalidModel
  expectRefused "null model"
    (admitAnthropic
      ("{\"model\":null,\"max_tokens\":16,\"messages\":" ++ messageList ++ "}")) .invalidModel
  expectRefused "array model"
    (admitAnthropic
      ("{\"model\":[],\"max_tokens\":16,\"messages\":" ++ messageList ++ "}")) .invalidModel

  -- Stream is optional: omitted or false is finite, true is stream, anything else is invalid.
  for badStream in ["\"true\"", "1", "null", "[]", "{}"] do
    expectRefused ("anthropic invalid stream " ++ badStream)
      (admitAnthropic (anthropicBodyWith (",\"stream\":" ++ badStream)))
      .invalidParameter (some "stream")
    pure ()

  -- Messages must be a non-empty array.
  expectRefused "missing messages"
    (admitAnthropic "{\"model\":\"claude-syn-messages\",\"max_tokens\":16}") .invalidMessages
  expectRefused "empty messages"
    (admitAnthropic
      "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":[]}") .invalidMessages
  expectRefused "non-array messages"
    (admitAnthropic
      "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":{}}") .invalidMessages
  expectRefused "string messages"
    (admitAnthropic
      "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":\"hi\"}") .invalidMessages
  expectRefused "null messages"
    (admitAnthropic
      "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":null}") .invalidMessages

  -- max_tokens must be a present positive decimal integer number.
  expectRefused "missing max_tokens"
    (admitAnthropic
      ("{\"model\":\"claude-syn-messages\",\"messages\":" ++ messageList ++ "}"))
    .invalidParameter (some "max_tokens")
  for badMaxTokens in ["0", "-1", "1.5", "1e2", "\"16\"", "true", "null", "[]", "{}"] do
    expectRefused ("anthropic invalid max_tokens " ++ badMaxTokens)
      (admitAnthropic
        ("{\"model\":\"claude-syn-messages\",\"max_tokens\":" ++ badMaxTokens ++
          ",\"messages\":" ++ messageList ++ "}"))
      .invalidParameter (some "max_tokens")
    pure ()

  -- Routing/authority overrides are refused with the decoded field name.
  let routingFields : List String := [
    "base_url", "api_base", "api_base_url", "endpoint", "host", "url", "uri",
    "authority", "target", "destination", "provider", "deployment", "upstream_model",
    "model_version", "credential", "api_key", "headers"
  ]
  for field in routingFields do
    expectRefused ("anthropic routing override " ++ field)
      (admitAnthropic (anthropicBodyWith (",\"" ++ field ++ "\":null")))
      .routingOverrideForbidden (some field)
    pure ()
  expectRefused "anthropic escaped routing override"
    (admitAnthropic (anthropicBodyWith ",\"\\u0062ase_url\":\"https://upstream.invalid\""))
    .routingOverrideForbidden (some "base_url")

  -- Privileged/provider-hosted modes are refused with the decoded field name.
  let privilegedFields : List String := [
    "web_search", "web_search_options", "file_search", "store", "background",
    "batch", "async", "persistent"
  ]
  for field in privilegedFields do
    expectRefused ("anthropic privileged mode " ++ field)
      (admitAnthropic (anthropicBodyWith (",\"" ++ field ++ "\":true")))
      .unsupportedMode (some field)
    pure ()
  expectRefused "anthropic escaped privileged mode"
    (admitAnthropic (anthropicBodyWith ",\"\\u0073tore\":true"))
    .unsupportedMode (some "store")

  -- Accepted bodies: omitted stream defaults to finite.
  let omittedBody := anthropicBodyWith ""
  let omittedSummary ← expectAccepted "omitted stream" omittedBody "claude-syn-messages" .finite
  ensure (omittedSummary.nativeHeaderCount == 0) "omitted stream native headers"

  -- Explicit stream false is finite, true is stream, with member order preserved.
  let falseBody := anthropicBodyWith ",\"stream\":false"
  let _ ← expectAccepted "stream false" falseBody "claude-syn-messages" .finite
  let trueBody :=
    "{\"stream\":true,\"model\":\"claude-syn-stream\",\"max_tokens\":1," ++
      "\"messages\":" ++ messageList ++ "}"
  let _ ← expectAccepted "stream true" trueBody "claude-syn-stream" .stream

  -- Unknown generation fields and extensions are inert, including UTF-8 content.
  let extensionBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":64,\"temperature\":0.0," ++
      "\"top_p\":1,\"top_k\":4,\"system\":\"synthetic system\",\"stop_sequences\":[\"STOP\"]," ++
      "\"tool_choice\":{\"type\":\"auto\"},\"tools\":[]," ++
      "\"metadata\":{\"user_id\":\"synthetic\"}," ++
      "\"extra_extension\":{\"note\":\"héllo-😀\",\"secret\":\"synthetic-payload-xyz\"}," ++
      "\"messages\":[{\"role\":\"user\",\"content\":\"héllo-😀\"}]}"
  let extensionSummary ← expectAccepted "inert extensions" extensionBody
    "claude-syn-messages" .finite
  ensure (!containsSubstr (reprStr extensionSummary) "synthetic-payload-xyz")
    "summary exposed extension payload"
  ensure (!containsSubstr (reprStr extensionSummary) "héllo-😀")
    "summary exposed UTF-8 payload"

  -- Legal trailing JSON whitespace is admitted and counted in the body byte count.
  let trailingBody := anthropicBodyWith "" ++ " \t\r\n"
  let _ ← expectAccepted "trailing whitespace" trailingBody "claude-syn-messages" .finite

  -- Escaped selector keys decode before matching.
  let escapedSelectorBody :=
    "{\"\\u006dodel\":\"claude-syn-escaped\",\"\\u006dax_tokens\":16," ++
      "\"messages\":" ++ messageList ++ "}"
  let _ ← expectAccepted "escaped selector keys" escapedSelectorBody
    "claude-syn-escaped" .finite

  -- The existing synthetic Anthropic Messages fixture is admitted as stream.
  let fixtureBytes ← readFixtureBytes root "anthropic_messages" "request.json"
  let fixtureAdmitted ← expectOk "anthropic fixture admission"
    (admit RequestLimits.default
      (reqBytes anthropic .messages fixtureBytes))
  let fixtureSummary := summary fixtureAdmitted
  checkSummary "anthropic fixture admission" fixtureSummary anthropic .messages
    "claude-syn-messages" .stream fixtureBytes
  ensure (fixtureSummary.bodyBytesCount == fixtureBytes.size)
    "anthropic fixture: native byte count changed"

  -- The provider entry point forwards admission unchanged.
  match Llm.Anthropic.admit RequestLimits.default (req anthropic .messages omittedBody) with
  | .error e => throw <| IO.userError s!"anthropic entry point refused: {e.code.wireName}"
  | .ok request =>
      let s := summary request
      ensure (s.requestedModel == "claude-syn-messages") "anthropic entry point model"
      ensure (s.mode == .finite) "anthropic entry point mode"
      ensure (s.bodyBytesCount == omittedBody.toUTF8.size) "anthropic entry point size"

  -- Unknown provider refusal control: a different provider is still refused before parsing.
  let unknown ← requireProvider "other"
  expectRefused "unknown provider refusal control"
    (admit RequestLimits.default (req unknown .messages "not json"))
    .unsupportedParameter (some "provider")

  -- DeepSeek and OpenAI admission behavior is unchanged.
  let deepSeekBody :=
    "{\"model\":\"deepseek-chat\",\"messages\":" ++ messageList ++ "}"
  let deepSeekAdmitted ← expectOk "deepseek admission control"
    (admit RequestLimits.default (req ProviderId.deepSeek .chatCompletions deepSeekBody))
  checkSummary "deepseek admission control" (summary deepSeekAdmitted)
    ProviderId.deepSeek .chatCompletions "deepseek-chat" .finite deepSeekBody.toUTF8

  let openAI ← requireProvider "openai"
  let openAIChatBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":" ++ messageList ++ "}"
  let openAIChatAdmitted ← expectOk "openai chat admission control"
    (admit RequestLimits.default (req openAI .chatCompletions openAIChatBody))
  checkSummary "openai chat admission control" (summary openAIChatAdmitted)
    openAI .chatCompletions "gpt-syn-chat" .finite openAIChatBody.toUTF8

  let openAIResponsesBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic prompt\"}"
  let openAIResponsesAdmitted ← expectOk "openai responses admission control"
    (admit RequestLimits.default (req openAI .responses openAIResponsesBody))
  checkSummary "openai responses admission control" (summary openAIResponsesAdmitted)
    openAI .responses "gpt-syn-responses" .finite openAIResponsesBody.toUTF8

  expectRefused "deepseek messages still unsupported"
    (admit RequestLimits.default (req ProviderId.deepSeek .messages deepSeekBody))
    .unsupportedParameter (some "operation")
  expectRefused "openai messages still unsupported"
    (admit RequestLimits.default (req openAI .messages openAIChatBody))
    .unsupportedParameter (some "operation")
  expectRefused "deepseek routing override control"
    (admit RequestLimits.default
      (req ProviderId.deepSeek .chatCompletions
        ("{\"model\":\"deepseek-chat\",\"messages\":" ++ messageList ++
          ",\"base_url\":\"https://upstream.invalid\"}")))
    .routingOverrideForbidden (some "base_url")

  IO.println "anthropic_messages_check: PASS"
