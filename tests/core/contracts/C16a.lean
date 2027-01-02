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

def expectAccepted (name body model : String) (mode : Mode) :
    IO Llm.Request.RequestSummary := do
  let bytes := body.toUTF8
  let provider ← expectOk s!"{name}: provider openai" (ProviderId.ofString "openai")
  ensure (ProviderId.value provider == "openai")
    s!"{name}: provider wire name control failed for openai"
  match Llm.Request.admit RequestLimits.default {
      provider := provider
      operation := .chatCompletions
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
      ensure (summary.operation == .chatCompletions)
        s!"{name}: summary operation {repr summary.operation}, expected chatCompletions"
      ensure (summary.requestedModel == model)
        s!"{name}: summary requestedModel {repr summary.requestedModel}, expected {repr model}"
      ensure (summary.mode == mode)
        s!"{name}: summary mode {repr summary.mode}, expected {repr mode}"
      ensure (summary.bodyBytesCount == bytes.size)
        s!"{name}: summary bodyBytesCount {summary.bodyBytesCount}, expected {bytes.size}"
      ensure (summary.nativeHeaderCount == 0)
        s!"{name}: summary nativeHeaderCount {summary.nativeHeaderCount}, expected 0"
      pure summary

def expectOpenAIRefusal (name body : String) (code : ErrorCode)
    (param : Option String) : IO Unit := do
  let res ← admitString "openai" .chatCompletions body
  expectRefusal name res code param

def main : IO Unit := do
  -- Accepted OpenAI Chat Completions shapes: omitted, false and true stream, inert fields,
  -- and trailing whitespace; summary bodyBytesCount equals the input UTF-8 byte count.
  let minimalBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai admission prompt\"}]}"
  let _ ← expectAccepted "openai omitted stream" minimalBody "gpt-syn-chat" .finite

  let falseBody :=
    "{\"model\":\"gpt-syn-chat\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai finite prompt\"}]}"
  ensure (containsSubstr falseBody "\"stream\":false")
    "openai stream false: missing stream false control"
  let _ ← expectAccepted "openai stream false" falseBody "gpt-syn-chat" .finite

  let trueBody :=
    "{\"model\":\"gpt-syn-chat\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai stream prompt\"}]}"
  ensure (containsSubstr trueBody "\"stream\":true")
    "openai stream true: missing stream true control"
  let _ ← expectAccepted "openai stream true" trueBody "gpt-syn-chat" .stream

  let inertMarker := "synthetic-openai-inert-marker"
  let inertBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai inert field\"}],\"temperature\":0.25,\"synthetic_extension\":{\"note\":\"synthetic-openai-inert-marker\"}}"
  ensure (containsSubstr inertBody inertMarker)
    "openai inert extensions: raw body lacks marker control"
  let inertSummary ← expectAccepted "openai inert extensions" inertBody "gpt-syn-chat" .finite
  let inertRendered := s!"{repr inertSummary}"
  ensure (!containsSubstr inertRendered inertMarker)
    "openai inert extensions: summary rendering exposes inert marker"

  let trailingBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai trailing\"}]} \t\r\n"
  ensure (trailingBody.endsWith " \t\r\n")
    "openai trailing whitespace: body lacks expected trailing bytes control"
  let _ ← expectAccepted "openai trailing whitespace" trailingBody "gpt-syn-chat" .finite

  -- Strict JSON and structural refusals.
  let invalidJsonBody := "{\"model\":\"gpt-syn-chat\",\"messages\":["
  expectOpenAIRefusal "openai invalid JSON" invalidJsonBody .invalidJson none
  let trailingValueBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{}]} {}"
  ensure (containsSubstr trailingValueBody "} {}")
    "openai trailing value: missing trailing value control"
  expectOpenAIRefusal "openai trailing value" trailingValueBody .invalidJson none
  let nonObjectBody :=
    "[{\"model\":\"gpt-syn-chat\",\"messages\":[{}]}]"
  ensure (nonObjectBody.startsWith "[")
    "openai non-object root: missing array root control"
  expectOpenAIRefusal "openai non-object root" nonObjectBody .invalidBody none

  let duplicateBody :=
    "{\"model\":\"gpt-syn-chat\",\"model\":\"gpt-syn-other\",\"messages\":[{}]}"
  expectOpenAIRefusal "openai duplicate key" duplicateBody .duplicateJsonKey none

  let escapedDuplicateBody :=
    "{\"model\":\"gpt-syn-chat\",\"\\u006dodel\":\"gpt-syn-other\",\"messages\":[{}]}"
  ensure (containsSubstr escapedDuplicateBody "\\u006dodel")
    "openai escaped duplicate: missing escaped key spelling control"
  ensure (containsSubstr escapedDuplicateBody "\"model\"")
    "openai escaped duplicate: missing plain model key control"
  expectOpenAIRefusal "openai escaped duplicate key" escapedDuplicateBody .duplicateJsonKey none

  let missingModelBody := "{\"messages\":[{\"role\":\"user\"}]}"
  ensure (!containsSubstr missingModelBody "\"model\"")
    "openai missing model: control body unexpectedly contains model"
  expectOpenAIRefusal "openai missing model" missingModelBody .invalidModel none

  let emptyModelBody := "{\"model\":\"\",\"messages\":[{}]}"
  ensure (containsSubstr emptyModelBody "\"model\":\"\"")
    "openai empty model: missing empty model control"
  expectOpenAIRefusal "openai empty model" emptyModelBody .invalidModel none

  let numericModelBody := "{\"model\":123,\"messages\":[{}]}"
  ensure (containsSubstr numericModelBody "\"model\":123")
    "openai numeric model: missing numeric model control"
  expectOpenAIRefusal "openai numeric model" numericModelBody .invalidModel none

  let nullModelBody := "{\"model\":null,\"messages\":[{}]}"
  ensure (containsSubstr nullModelBody "\"model\":null")
    "openai null model: missing null model control"
  expectOpenAIRefusal "openai null model" nullModelBody .invalidModel none

  let missingMessagesBody := "{\"model\":\"gpt-syn-chat\"}"
  ensure (!containsSubstr missingMessagesBody "\"messages\"")
    "openai missing messages: control body unexpectedly contains messages"
  expectOpenAIRefusal "openai missing messages" missingMessagesBody .invalidMessages none

  let emptyMessagesBody := "{\"model\":\"gpt-syn-chat\",\"messages\":[]}"
  ensure (containsSubstr emptyMessagesBody "\"messages\":[]")
    "openai empty messages: missing empty array control"
  expectOpenAIRefusal "openai empty messages" emptyMessagesBody .invalidMessages none

  let nonArrayMessagesBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":{\"role\":\"user\"}}"
  ensure (containsSubstr nonArrayMessagesBody "\"messages\":{\"role\":\"user\"}")
    "openai non-array messages: missing object messages control"
  expectOpenAIRefusal "openai non-array messages" nonArrayMessagesBody .invalidMessages none

  let stringStreamBody :=
    "{\"model\":\"gpt-syn-chat\",\"stream\":\"true\",\"messages\":[{}]}"
  ensure (containsSubstr stringStreamBody "\"stream\":\"true\"")
    "openai string stream: missing string stream control"
  expectOpenAIRefusal "openai string stream" stringStreamBody
    .invalidParameter (some "stream")

  let numericStreamBody :=
    "{\"model\":\"gpt-syn-chat\",\"stream\":1,\"messages\":[{}]}"
  ensure (containsSubstr numericStreamBody "\"stream\":1")
    "openai numeric stream: missing numeric stream control"
  expectOpenAIRefusal "openai numeric stream" numericStreamBody
    .invalidParameter (some "stream")

  -- Routing/authority override fields, including an escaped key spelling.
  let routingBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{}],\"base_url\":\"synthetic-route-marker\"}"
  ensure (containsSubstr routingBody "\"base_url\"")
    "openai routing override: missing base_url control"
  expectOpenAIRefusal "openai routing override base_url" routingBody
    .routingOverrideForbidden (some "base_url")

  let escapedRoutingBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{}],\"\\u0062ase_url\":\"synthetic-route-marker\"}"
  ensure (containsSubstr escapedRoutingBody "\\u0062ase_url")
    "openai escaped routing override: missing escaped spelling control"
  ensure (!containsSubstr escapedRoutingBody "\"base_url\"")
    "openai escaped routing override: control unexpectedly contains plain key"
  expectOpenAIRefusal "openai escaped routing override" escapedRoutingBody
    .routingOverrideForbidden (some "base_url")

  let headersBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{}],\"headers\":{}}"
  ensure (containsSubstr headersBody "\"headers\"")
    "openai routing override headers: missing headers control"
  expectOpenAIRefusal "openai routing override headers" headersBody
    .routingOverrideForbidden (some "headers")

  -- Privileged mode fields, including an escaped key spelling.
  let webSearchBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{}],\"web_search\":true}"
  ensure (containsSubstr webSearchBody "\"web_search\"")
    "openai privileged mode: missing web_search control"
  expectOpenAIRefusal "openai privileged web_search" webSearchBody
    .unsupportedMode (some "web_search")

  let escapedWebSearchBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{}],\"\\u0077eb_search\":true}"
  ensure (containsSubstr escapedWebSearchBody "\\u0077eb_search")
    "openai escaped privileged mode: missing escaped spelling control"
  ensure (!containsSubstr escapedWebSearchBody "\"web_search\"")
    "openai escaped privileged mode: control unexpectedly contains plain key"
  expectOpenAIRefusal "openai escaped privileged mode" escapedWebSearchBody
    .unsupportedMode (some "web_search")

  let storeBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{}],\"store\":true}"
  ensure (containsSubstr storeBody "\"store\"")
    "openai privileged mode store: missing store control"
  expectOpenAIRefusal "openai privileged store" storeBody
    .unsupportedMode (some "store")

  -- Native headers are refused before body parsing.
  let headerRes ← admitString "openai" .chatCompletions "not json"
    [("X-Synthetic-Header", "synthetic-value")]
  expectRefusal "openai native headers" headerRes .unsupportedHeader none

  -- Over-limit body is refused before JSON parsing.
  let overLimitLimits := { RequestLimits.default with maxBodyBytes := 8 }
  let overLimitBody := "not json!"
  ensure (overLimitLimits.exceedsBodyBytes overLimitBody.toUTF8.size)
    "openai over-limit body: body size does not exceed the test bound"
  let overLimitRes ← admitString "openai" .chatCompletions overLimitBody [] overLimitLimits
  expectRefusal "openai over-limit body" overLimitRes .requestTooLarge none

  -- Providers other than deepseek and openai, and unsupported OpenAI operations, are refused
  -- before JSON parsing. The refusal detector control matches an actually refused provider.
  let otherRes ← admitString "other" .chatCompletions "not json"
  match otherRes with
  | .error error =>
      ensure (error.code == .unsupportedParameter && error.param == some "provider")
        "refusal detector control: refused provider did not yield unsupported provider"
      expectRefusal "refusal detector control" otherRes .unsupportedParameter (some "provider")
  | .ok _ =>
      throw <| IO.userError "refusal detector control: expected refused provider, got ok"
  for providerName in ["azure", "other"] do
    let res ← admitString providerName .chatCompletions "not json"
    expectRefusal s!"unsupported provider {providerName}" res
      .unsupportedParameter (some "provider")
  let anthropicRes ← admitString "anthropic" .chatCompletions "not json"
  expectRefusal "anthropic chatCompletions unsupported operation" anthropicRes
    .unsupportedParameter (some "operation")
  let messagesRes ← admitString "openai" .messages "not json"
  expectRefusal "openai messages unsupported operation" messagesRes
    .unsupportedParameter (some "operation")
  let responsesRes ← admitString "openai" .responses "not json"
  expectRefusal "openai responses reaches strict JSON parsing" responsesRes
    .invalidJson none

  IO.println "C16a: PASS"
