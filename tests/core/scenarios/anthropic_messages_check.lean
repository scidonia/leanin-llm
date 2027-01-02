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

  -- Planning and provider-prepared upstream request.
  let rawKey := "synth-anthropic-key-123"
  let anthropicRequest ← expectOk "anthropic planning admission"
    (admit RequestLimits.default (req anthropic .messages omittedBody))
  let planOriginValue ← expectOk "anthropic deployment origin"
    (Origin.ofString "https://anthropic.synthetic.invalid")
  let planDeploymentId ← expectOk "anthropic deployment id"
    (DeploymentId.ofString "deploy-anthropic-syn")
  let planCredentialRef ← expectOk "anthropic deployment credential ref"
    (CredentialRef.ofString "env:ANTHROPIC_SYN_KEY")
  let baseDeployment : Deployment := {
    id := planDeploymentId
    provider := anthropic
    operation := .messages
    requestedModel := "claude-syn-messages"
    upstreamModel := none
    origin := planOriginValue
    apiVersion := some "2023-syn-06-01"
    betaVersion := none
    credentialRef := planCredentialRef
    usageRole := .owner
  }
  let registryOf (name : String) (deployment : Deployment) : IO DeploymentRegistry :=
    expectOk name (DeploymentRegistry.ofList [deployment])

  -- Deployment resolution and plan accessors.
  let plainRegistry ← registryOf "anthropic registry" baseDeployment
  let plan ← expectOk "anthropic plan" (Llm.Anthropic.plan plainRegistry anthropicRequest)
  let planSummaryValue := Llm.Anthropic.summary plan
  checkSummary "anthropic plan summary" planSummaryValue anthropic .messages
    "claude-syn-messages" .finite omittedBody.toUTF8
  ensure (DeploymentId.value (Llm.Anthropic.deploymentId plan) == "deploy-anthropic-syn")
    s!"anthropic plan deployment id: {DeploymentId.value (Llm.Anthropic.deploymentId plan)}"
  ensure (Llm.Anthropic.requestedModel plan == "claude-syn-messages")
    "anthropic plan requested model"
  ensure (Llm.Anthropic.upstreamModel plan == "claude-syn-messages")
    "anthropic plan upstream model"
  ensure (Llm.Anthropic.mode plan == .finite) "anthropic plan mode"
  ensure (Llm.Anthropic.usageRole plan == .owner) "anthropic plan usage role"
  ensure (Llm.Anthropic.bodyBytesCount plan == omittedBody.toUTF8.size)
    "anthropic plan body byte count"
  ensure (Origin.render (Llm.Anthropic.origin plan) == "https://anthropic.synthetic.invalid")
    "anthropic plan origin"
  ensure (Llm.Anthropic.apiVersion plan == some "2023-syn-06-01")
    "anthropic plan apiVersion"
  ensure (Llm.Anthropic.betaVersion plan == none) "anthropic plan betaVersion default"
  ensure (credentialRefLabel (Llm.Anthropic.credentialRef plan) == "env:ANTHROPIC_SYN_KEY")
    "anthropic plan credential ref"
  let directPlan ← expectOk "anthropic request plan"
    (Llm.Request.plan plainRegistry anthropicRequest)
  ensure (Llm.Request.planUpstreamModel directPlan == "claude-syn-messages")
    "anthropic direct request plan upstream model"

  -- Plan refusals: missing deployment, model rewrite, missing apiVersion.
  let absentRequest ← expectOk "anthropic absent model admission"
    (admit RequestLimits.default
      (req anthropic .messages (anthropicBodyWith "" "claude-syn-absent")))
  expectRefusal "anthropic missing deployment"
    (Llm.Anthropic.plan plainRegistry absentRequest)
    .deploymentNotFound none
  let rewriteId ← expectOk "anthropic rewrite deployment id"
    (DeploymentId.ofString "deploy-anthropic-rewrite")
  let rewriteDeployment : Deployment := {
    baseDeployment with
    id := rewriteId
    upstreamModel := some "claude-syn-rewritten"
  }
  let rewriteRegistry ← registryOf "anthropic rewrite registry" rewriteDeployment
  expectRefusal "anthropic model rewrite"
    (Llm.Anthropic.plan rewriteRegistry anthropicRequest)
    .modelRewriteUnsupported none
  let noVersionId ← expectOk "anthropic no-version deployment id"
    (DeploymentId.ofString "deploy-anthropic-noversion")
  let noVersionDeployment : Deployment := {
    baseDeployment with
    id := noVersionId
    apiVersion := none
  }
  let noVersionRegistry ← registryOf "anthropic no-version registry" noVersionDeployment
  expectRefusal "anthropic missing apiVersion"
    (Llm.Anthropic.plan noVersionRegistry anthropicRequest)
    .invalidApiVersion (some "apiVersion")

  -- Invalid configured betaVersion is refused by registry validation.
  let badBetaDeployment : Deployment := {
    baseDeployment with
    betaVersion := some "beta with space"
  }
  expectRefusal "anthropic invalid betaVersion registry"
    (DeploymentRegistry.ofList [badBetaDeployment])
    .invalidApiVersion (some "betaVersion")
  let emptyBetaDeployment : Deployment := {
    baseDeployment with
    betaVersion := some ""
  }
  expectRefusal "anthropic empty betaVersion registry"
    (DeploymentRegistry.ofList [emptyBetaDeployment])
    .invalidApiVersion (some "betaVersion")

  -- Credential validation and raw x-api-key projection.
  let credential ← expectOk "anthropic credential"
    (Llm.Anthropic.Credential.ofSecret rawKey)
  ensure (Llm.Anthropic.Credential.apiKeyHeaderValue credential == rawKey)
    "anthropic credential projection"
  for badSecret in ["", "has space", "tab\tkey", "line\nkey", "café"] do
    expectRefusal ("anthropic credential rejected " ++ reprStr badSecret)
      (Llm.Anthropic.Credential.ofSecret badSecret)
      .invalidCredential none

  -- Prepared upstream with beta absent: six ordered headers, no Authorization.
  let upstream ← expectOk "anthropic upstream"
    (Llm.Anthropic.buildUpstreamRequest plan credential)
  ensure (Llm.Request.method upstream == "POST") "anthropic upstream method"
  ensure (Llm.Request.origin upstream == "https://anthropic.synthetic.invalid")
    "anthropic upstream origin"
  ensure (Llm.Request.path upstream == "/v1/messages") "anthropic upstream path"
  ensure (Llm.Request.query upstream == none) "anthropic upstream query"
  ensure (Llm.Request.bodyBytes upstream == omittedBody.toUTF8)
    "anthropic upstream body bytes"
  let omittedLength := toString omittedBody.toUTF8.size
  let expectedHeaders6 : List (String × String) := [
    ("Host", "anthropic.synthetic.invalid"),
    ("x-api-key", rawKey),
    ("anthropic-version", "2023-syn-06-01"),
    ("Content-Type", "application/json"),
    ("Content-Length", omittedLength),
    ("Accept", "application/json")
  ]
  ensure (Llm.Request.headers upstream == expectedHeaders6)
    s!"anthropic six headers: {repr (Llm.Request.headers upstream)}"
  let names6 := (Llm.Request.headers upstream).map (fun (name, _) => name)
  ensure (names6.length == 6) s!"anthropic header count {names6.length}"
  ensure (!names6.contains "Authorization") "anthropic upstream emitted Authorization"
  ensure (names6[1]? == some "x-api-key") "anthropic second header is not x-api-key"

  -- Direct builder call with a raw key works; a Bearer value is refused.
  let directUpstream ← expectOk "anthropic direct upstream"
    (Llm.Request.buildPreparedUpstream plan rawKey)
  ensure (Llm.Request.headers directUpstream == expectedHeaders6)
    "anthropic direct upstream headers differ"
  expectRefusal "anthropic direct Bearer rejected"
    (Llm.Request.buildPreparedUpstream plan ("Bearer " ++ rawKey))
    .invalidCredential none
  let longKey := String.ofList (List.replicate 9000 'a')
  expectRefusal "anthropic over-bound raw key"
    (Llm.Request.buildPreparedUpstream plan longKey)
    .invalidHeaderValue (some "x-api-key")

  -- Configured betaVersion adds anthropic-beta as the fourth header.
  let betaId ← expectOk "anthropic beta deployment id"
    (DeploymentId.ofString "deploy-anthropic-beta")
  let betaDeployment : Deployment := {
    baseDeployment with
    id := betaId
    betaVersion := some "beta-syn-1"
  }
  let betaRegistry ← registryOf "anthropic beta registry" betaDeployment
  let betaPlan ← expectOk "anthropic beta plan"
    (Llm.Anthropic.plan betaRegistry anthropicRequest)
  ensure (Llm.Anthropic.betaVersion betaPlan == some "beta-syn-1")
    "anthropic beta plan betaVersion"
  let betaUpstream ← expectOk "anthropic beta upstream"
    (Llm.Anthropic.buildUpstreamRequest betaPlan credential)
  let expectedHeaders7 : List (String × String) := [
    ("Host", "anthropic.synthetic.invalid"),
    ("x-api-key", rawKey),
    ("anthropic-version", "2023-syn-06-01"),
    ("anthropic-beta", "beta-syn-1"),
    ("Content-Type", "application/json"),
    ("Content-Length", omittedLength),
    ("Accept", "application/json")
  ]
  ensure (Llm.Request.headers betaUpstream == expectedHeaders7)
    s!"anthropic seven headers: {repr (Llm.Request.headers betaUpstream)}"
  ensure ((Llm.Request.headers betaUpstream)[3]? == some ("anthropic-beta", "beta-syn-1"))
    "anthropic anthropic-beta header position"
  ensure ((Llm.Request.headers betaUpstream).length == 7)
    "anthropic beta header count"
  ensure (Llm.Request.path betaUpstream == "/v1/messages"
      && Llm.Request.query betaUpstream == none)
    "anthropic beta upstream path/query"

  -- Stream mode selects text/event-stream Accept.
  let streamRequest ← expectOk "anthropic stream planning admission"
    (admit RequestLimits.default (req anthropic .messages trueBody))
  let streamId ← expectOk "anthropic stream deployment id"
    (DeploymentId.ofString "deploy-anthropic-stream")
  let streamDeployment : Deployment := {
    baseDeployment with
    id := streamId
    requestedModel := "claude-syn-stream"
  }
  let streamRegistry ← registryOf "anthropic stream registry" streamDeployment
  let streamPlan ← expectOk "anthropic stream plan"
    (Llm.Anthropic.plan streamRegistry streamRequest)
  ensure (Llm.Anthropic.mode streamPlan == .stream) "anthropic stream plan mode"
  let streamUpstream ← expectOk "anthropic stream upstream"
    (Llm.Anthropic.buildUpstreamRequest streamPlan credential)
  ensure (Llm.Request.headers streamUpstream == [
    ("Host", "anthropic.synthetic.invalid"),
    ("x-api-key", rawKey),
    ("anthropic-version", "2023-syn-06-01"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString trueBody.toUTF8.size),
    ("Accept", "text/event-stream")
  ]) s!"anthropic stream headers: {repr (Llm.Request.headers streamUpstream)}"

  -- Sealed body bytes are preserved exactly, including UTF-8 and trailing whitespace.
  let trailingRequest ← expectOk "anthropic trailing planning admission"
    (admit RequestLimits.default (req anthropic .messages trailingBody))
  let trailingPlan ← expectOk "anthropic trailing plan"
    (Llm.Request.plan plainRegistry trailingRequest)
  let trailingUpstream ← expectOk "anthropic trailing upstream"
    (Llm.Request.buildPreparedUpstream trailingPlan rawKey)
  ensure (Llm.Request.bodyBytes trailingUpstream == trailingBody.toUTF8)
    "anthropic trailing whitespace bytes changed"
  let extensionRequest ← expectOk "anthropic extension planning admission"
    (admit RequestLimits.default (req anthropic .messages extensionBody))
  let extensionPlan ← expectOk "anthropic extension plan"
    (Llm.Request.plan plainRegistry extensionRequest)
  let extensionUpstream ← expectOk "anthropic extension upstream"
    (Llm.Request.buildPreparedUpstream extensionPlan rawKey)
  ensure (Llm.Request.bodyBytes extensionUpstream == extensionBody.toUTF8)
    "anthropic UTF-8 body bytes changed"
  ensure (containsSubstr extensionBody "héllo-😀") "UTF-8 body control"

  -- Non-Anthropic planning and prepared upstream behavior is unchanged.
  let dsBody :=
    "{\"model\":\"deepseek-plan-syn\",\"messages\":" ++ messageList ++ "}"
  let dsRequest ← expectOk "deepseek planning admission"
    (admit RequestLimits.default
      (req ProviderId.deepSeek .chatCompletions dsBody))
  let dsId ← expectOk "deepseek deployment id"
    (DeploymentId.ofString "deploy-deepseek-syn")
  let dsOrigin ← expectOk "deepseek origin"
    (Origin.ofString "https://deepseek.synthetic.invalid")
  let dsRef ← expectOk "deepseek credential ref"
    (CredentialRef.ofString "env:DEEPSEEK_SYN_KEY")
  let dsDeployment : Deployment := {
    id := dsId
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "deepseek-plan-syn"
    upstreamModel := none
    origin := dsOrigin
    apiVersion := none
    credentialRef := dsRef
    usageRole := .owner
  }
  let dsRegistry ← registryOf "deepseek registry" dsDeployment
  let dsPlan ← expectOk "deepseek plan control"
    (Llm.DeepSeek.plan dsRegistry dsRequest)
  let dsBearer := "Bearer synth-deepseek-key"
  let dsUpstream ← expectOk "deepseek upstream control"
    (Llm.Request.buildPreparedUpstream dsPlan dsBearer)
  ensure (Llm.Request.method dsUpstream == "POST"
      && Llm.Request.origin dsUpstream == "https://deepseek.synthetic.invalid"
      && Llm.Request.path dsUpstream == "/chat/completions"
      && Llm.Request.query dsUpstream == none)
    "deepseek prepared upstream shape changed"
  ensure (Llm.Request.bodyBytes dsUpstream == dsBody.toUTF8)
    "deepseek prepared upstream body changed"
  ensure (Llm.Request.headers dsUpstream == [
    ("Host", "deepseek.synthetic.invalid"),
    ("Authorization", dsBearer),
    ("Content-Type", "application/json"),
    ("Content-Length", toString dsBody.toUTF8.size),
    ("Accept", "application/json")
  ]) s!"deepseek prepared headers: {repr (Llm.Request.headers dsUpstream)}"
  expectRefusal "deepseek raw key control"
    (Llm.Request.buildPreparedUpstream dsPlan "synth-deepseek-key")
    .invalidCredential none

  let openAIChatBodyPlan :=
    "{\"model\":\"gpt-syn-chat-plan\",\"messages\":" ++ messageList ++ "}"
  let openAIChatRequest ← expectOk "openai chat planning admission"
    (admit RequestLimits.default
      (req openAI .chatCompletions openAIChatBodyPlan))
  let oaId ← expectOk "openai chat deployment id"
    (DeploymentId.ofString "deploy-openai-chat-syn")
  let oaOrigin ← expectOk "openai origin"
    (Origin.ofString "https://openai.synthetic.invalid")
  let oaRef ← expectOk "openai credential ref"
    (CredentialRef.ofString "env:OPENAI_SYN_KEY")
  let oaChatDeployment : Deployment := {
    id := oaId
    provider := openAI
    operation := .chatCompletions
    requestedModel := "gpt-syn-chat-plan"
    upstreamModel := none
    origin := oaOrigin
    apiVersion := none
    credentialRef := oaRef
    usageRole := .owner
  }
  let oaChatRegistry ← registryOf "openai chat registry" oaChatDeployment
  let oaChatPlan ← expectOk "openai chat plan control"
    (Llm.Request.plan oaChatRegistry openAIChatRequest)
  let openAIBearer := "Bearer synth-openai-key"
  let oaChatUpstream ← expectOk "openai chat upstream control"
    (Llm.Request.buildPreparedUpstream oaChatPlan openAIBearer)
  ensure (Llm.Request.method oaChatUpstream == "POST"
      && Llm.Request.origin oaChatUpstream == "https://openai.synthetic.invalid"
      && Llm.Request.path oaChatUpstream == "/v1/chat/completions"
      && Llm.Request.query oaChatUpstream == none)
    "openai chat prepared upstream shape changed"
  ensure (Llm.Request.headers oaChatUpstream == [
    ("Host", "openai.synthetic.invalid"),
    ("Authorization", openAIBearer),
    ("Content-Type", "application/json"),
    ("Content-Length", toString openAIChatBodyPlan.toUTF8.size),
    ("Accept", "application/json")
  ]) s!"openai chat prepared headers: {repr (Llm.Request.headers oaChatUpstream)}"

  let openAIResponsesBodyPlan :=
    "{\"model\":\"gpt-syn-responses-plan\",\"input\":\"synthetic prompt\"}"
  let openAIResponsesRequest ← expectOk "openai responses planning admission"
    (admit RequestLimits.default
      (req openAI .responses openAIResponsesBodyPlan))
  let oaRespId ← expectOk "openai responses deployment id"
    (DeploymentId.ofString "deploy-openai-responses-syn")
  let oaResponsesDeployment : Deployment := {
    id := oaRespId
    provider := openAI
    operation := .responses
    requestedModel := "gpt-syn-responses-plan"
    upstreamModel := none
    origin := oaOrigin
    apiVersion := none
    credentialRef := oaRef
    usageRole := .owner
  }
  let oaResponsesRegistry ← registryOf "openai responses registry" oaResponsesDeployment
  let oaResponsesPlan ← expectOk "openai responses plan control"
    (Llm.Request.plan oaResponsesRegistry openAIResponsesRequest)
  let oaResponsesUpstream ← expectOk "openai responses upstream control"
    (Llm.Request.buildPreparedUpstream oaResponsesPlan openAIBearer)
  ensure (Llm.Request.method oaResponsesUpstream == "POST"
      && Llm.Request.origin oaResponsesUpstream == "https://openai.synthetic.invalid"
      && Llm.Request.path oaResponsesUpstream == "/v1/responses"
      && Llm.Request.query oaResponsesUpstream == none)
    "openai responses prepared upstream shape changed"
  ensure (Llm.Request.headers oaResponsesUpstream == [
    ("Host", "openai.synthetic.invalid"),
    ("Authorization", openAIBearer),
    ("Content-Type", "application/json"),
    ("Content-Length", toString openAIResponsesBodyPlan.toUTF8.size),
    ("Accept", "application/json")
  ]) s!"openai responses prepared headers: {repr (Llm.Request.headers oaResponsesUpstream)}"

  -- Facade entry points refuse a mismatched provider.
  expectRefusal "anthropic plan wrong provider"
    (Llm.Anthropic.plan plainRegistry deepSeekAdmitted)
    .unsupportedParameter (some "provider")
  expectRefusal "anthropic build wrong provider"
    (Llm.Anthropic.buildUpstreamRequest dsPlan credential)
    .unsupportedParameter (some "provider")

  IO.println "anthropic_messages_check: PASS"
