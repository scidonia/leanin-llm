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
  ensure (Llm.Anthropic.Credential.authorizationHeaderValue credential == rawKey)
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

  -- Finite classification.
  let expectFiniteOutcome (name : String) (status : Nat) (body : ByteArray)
      (outcome : Llm.Lifecycle.AttemptOutcome) : IO Llm.Anthropic.FiniteResult := do
    let result := Llm.Anthropic.classifyFinite status body
    ensure (result.outcome == outcome)
      s!"{name}: outcome {repr result.outcome}, expected {repr outcome}"
    pure result
  let expectSuccess (name : String) (body : String) : IO Llm.Snapshot.ObserveSnapshot := do
    let result ← expectFiniteOutcome name 200 body.toUTF8 .success
    ensure (result.snapshot.done) s!"{name}: snapshot not done"
    ensure (!result.snapshot.sawErrorEvent) s!"{name}: success snapshot saw error event"
    ensure (result.snapshot.errorEventType == none && result.snapshot.errorEventCode == none)
      s!"{name}: success snapshot retained error fields"
    ensure (result.snapshot.jsonEventCount == 1 && result.snapshot.eventCount == 0
        && result.snapshot.invalidEventCount == 0)
      s!"{name}: success snapshot event counts differ"
    ensure (!result.snapshot.trailingUsage && !result.snapshot.pendingEventAtEnd
        && !result.snapshot.observationTruncated && result.snapshot.breach.isNone)
      s!"{name}: success snapshot terminal flags differ"
    ensure (result.snapshot.observedBytes == body.toUTF8.size)
      s!"{name}: success snapshot observed bytes differ"
    pure result.snapshot
  let expectMalformed (name : String) (body : String) : IO Unit := do
    let result ← expectFiniteOutcome name 200 body.toUTF8 .malformedStream
    ensure (result.snapshot == Llm.Anthropic.malformedSnapshot body.toUTF8)
      s!"{name}: malformed snapshot differs: {repr result.snapshot}"
  let readFixtureText (name : String) : IO String := do
    let bytes ← readFixtureBytes root "anthropic_messages" name
    match String.fromUTF8? bytes with
    | some text => pure text
    | none => throw <| IO.userError s!"anthropic_messages/{name}: invalid UTF-8"

  -- Synthetic fixtures: text success.
  let textBytes ← readFixtureBytes root "anthropic_messages" "response_text.json"
  let textResult ← expectFiniteOutcome "anthropic text fixture" 200 textBytes .success
  let textSnap := textResult.snapshot
  ensure (textSnap.observedModel == some "claude-syn-messages")
    s!"anthropic text fixture: model {repr textSnap.observedModel}"
  ensure (textSnap.finishReason == some "end_turn")
    s!"anthropic text fixture: finish reason {repr textSnap.finishReason}"
  ensure (textSnap.usage.availability == .complete
      && textSnap.usage.input == .known 12
      && textSnap.usage.output == .known 7
      && textSnap.usage.totalReported == .missing
      && textSnap.usage.cacheRead == .missing
      && textSnap.usage.cacheWrite == .missing
      && textSnap.usage.reasoning == .missing
      && textSnap.usage.nativeExtras == []
      && textSnap.usage.derivedTotal == .known 19)
    s!"anthropic text fixture: usage {repr textSnap.usage}"
  ensure (textSnap.usageEventCount == 1 && textSnap.jsonEventCount == 1
      && textSnap.observedBytes == textBytes.size)
    s!"anthropic text fixture: counts {repr textSnap}"

  -- Synthetic fixtures: tool_use success with cache usage.
  let toolBytes ← readFixtureBytes root "anthropic_messages" "response_tool_use.json"
  let toolResult ← expectFiniteOutcome "anthropic tool_use fixture" 200 toolBytes .success
  let toolSnap := toolResult.snapshot
  ensure (toolSnap.observedModel == some "claude-syn-messages")
    "anthropic tool_use fixture: model"
  ensure (toolSnap.finishReason == some "tool_use")
    s!"anthropic tool_use fixture: finish reason {repr toolSnap.finishReason}"
  ensure (toolSnap.usage.availability == .complete
      && toolSnap.usage.input == .known 15
      && toolSnap.usage.output == .known 9
      && toolSnap.usage.totalReported == .missing
      && toolSnap.usage.cacheRead == .known 4
      && toolSnap.usage.cacheWrite == .known 6
      && toolSnap.usage.reasoning == .missing
      && toolSnap.usage.nativeExtras == []
      && toolSnap.usage.derivedTotal == .known 24)
    s!"anthropic tool_use fixture: usage {repr toolSnap.usage}"
  ensure (toolSnap.usageEventCount == 1 && toolSnap.observedBytes == toolBytes.size)
    "anthropic tool_use fixture: counts"
  ensure (!containsSubstr (reprStr toolSnap) "synthetic_tool"
      && containsSubstr (String.fromUTF8! toolBytes) "synthetic_tool")
    "anthropic tool_use fixture: block name payload retention detector"

  -- Synthetic fixtures: missing usage.
  let missingUsageBytes ←
    readFixtureBytes root "anthropic_messages" "response_missing_usage.json"
  let missingUsageResult ←
    expectFiniteOutcome "anthropic missing usage fixture" 200 missingUsageBytes .success
  let missingUsageSnap := missingUsageResult.snapshot
  ensure (missingUsageSnap.observedModel == some "claude-syn-messages")
    "anthropic missing usage fixture: model"
  ensure (missingUsageSnap.finishReason == some "max_tokens")
    "anthropic missing usage fixture: finish reason"
  ensure (missingUsageSnap.usage == Llm.Usage.UsageReport.empty
      && missingUsageSnap.usage.availability == .unknown
      && missingUsageSnap.usageEventCount == 0)
    s!"anthropic missing usage fixture: usage {repr missingUsageSnap.usage}"
  ensure (missingUsageSnap.observedBytes == missingUsageBytes.size)
    "anthropic missing usage fixture: observed bytes"

  -- Synthetic fixtures: provider error with bounded code and no message retention.
  let errorBytes ← readFixtureBytes root "anthropic_messages" "response_error.json"
  let errorFixtureText ← readFixtureText "response_error.json"
  ensure (containsSubstr errorFixtureText "synthetic provider error payload marker")
    "detector control: synthetic provider error message marker present in raw fixture"
  let errorResult ← expectFiniteOutcome "anthropic error fixture" 200 errorBytes
    (.providerError none (some "synthetic_error_code"))
  let errorSnap := errorResult.snapshot
  ensure (errorSnap.sawErrorEvent
      && errorSnap.errorEventType == some "invalid_request_error"
      && errorSnap.errorEventCode == some "synthetic_error_code")
    s!"anthropic error fixture: error fields {repr errorSnap}"
  ensure (errorSnap.observedModel == none && errorSnap.finishReason == none
      && errorSnap.usage == Llm.Usage.UsageReport.empty
      && errorSnap.usageEventCount == 0 && errorSnap.done
      && errorSnap.jsonEventCount == 1 && errorSnap.observedBytes == errorBytes.size)
    s!"anthropic error fixture: snapshot {repr errorSnap}"
  ensure (!containsSubstr (reprStr errorSnap) "synthetic provider error payload marker")
    "anthropic error fixture: snapshot retained provider message"
  ensure (!containsSubstr (reprStr errorResult) "synthetic provider error payload marker")
    "anthropic error fixture: result retained provider message"

  -- Inline success shapes: text, tool_use and inert object blocks beside a recognized block.
  let inlineTextBody :=
    "{\"type\":\"message\",\"model\":\"claude-syn-inline\",\"stop_reason\":\"end_turn\"," ++
      "\"content\":[{\"type\":\"thinking\",\"thinking\":\"synthetic\"}," ++
      "{\"type\":\"text\",\"text\":\"synthetic\"}]}"
  let inlineTextSnap ← expectSuccess "anthropic inline text with inert block" inlineTextBody
  ensure (inlineTextSnap.observedModel == some "claude-syn-inline"
      && inlineTextSnap.finishReason == some "end_turn")
    s!"anthropic inline text: snapshot {repr inlineTextSnap}"
  let inlineToolBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"tool_use\",\"name\":\"synthetic_tool\"," ++
      "\"input\":{\"secret\":\"synthetic-tool-argument\"}}]}"
  let inlineToolSnap ← expectSuccess "anthropic inline tool_use" inlineToolBody
  ensure (!containsSubstr (reprStr inlineToolSnap) "synthetic_tool")
    "anthropic inline tool_use: snapshot retained block name"
  let multiBlockBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}," ++
      "{\"type\":\"tool_use\",\"name\":\"synthetic_tool\",\"input\":{}}]}"
  let _ ← expectSuccess "anthropic inline text and tool_use" multiBlockBody

  -- Wrong or missing top-level type.
  expectMalformed "anthropic wrong top-level type"
    "{\"type\":\"event\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}"
  expectMalformed "anthropic error type without error object"
    "{\"type\":\"error\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}"
  expectMalformed "anthropic missing top-level type"
    "{\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}"
  expectMalformed "anthropic numeric top-level type"
    "{\"type\":1,\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}"

  -- Content must be a non-empty array of objects with at least one recognized block.
  expectMalformed "anthropic missing content" "{\"type\":\"message\"}"
  expectMalformed "anthropic empty content" "{\"type\":\"message\",\"content\":[]}"
  expectMalformed "anthropic object content"
    "{\"type\":\"message\",\"content\":{\"type\":\"text\",\"text\":\"synthetic\"}}"
  expectMalformed "anthropic string content" "{\"type\":\"message\",\"content\":\"synthetic\"}"
  expectMalformed "anthropic null content" "{\"type\":\"message\",\"content\":null}"
  expectMalformed "anthropic non-object content item"
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"},\"synthetic\"]}"
  expectMalformed "anthropic unknown block only"
    "{\"type\":\"message\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"synthetic\"}]}"
  expectMalformed "anthropic text block missing text"
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\"}]}"
  expectMalformed "anthropic text block non-string text"
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":1}]}"
  expectMalformed "anthropic tool_use block missing name"
    "{\"type\":\"message\",\"content\":[{\"type\":\"tool_use\",\"input\":{}}]}"
  expectMalformed "anthropic tool_use block non-string name"
    "{\"type\":\"message\",\"content\":[{\"type\":\"tool_use\",\"name\":null}]}"
  expectMalformed "anthropic non-object block type"
    "{\"type\":\"message\",\"content\":[{\"type\":1,\"text\":\"synthetic\"}]}"

  -- stop_reason raw variants map to finishReason; absent or non-string is none.
  for reason in ["end_turn", "max_tokens", "stop_sequence", "tool_use", "pause_turn", "refusal"] do
    let body :=
      "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
        "\"stop_reason\":\"" ++ reason ++ "\"}"
    let snap ← expectSuccess ("anthropic stop_reason " ++ reason) body
    ensure (snap.finishReason == some reason)
      s!"anthropic stop_reason {reason}: {repr snap.finishReason}"
  for badStopReason in ["1", "null", "[]", "{}"] do
    let body :=
      "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
        "\"stop_reason\":" ++ badStopReason ++ "}"
    let snap ← expectSuccess ("anthropic bad stop_reason " ++ badStopReason) body
    ensure (snap.finishReason == none)
      s!"anthropic bad stop_reason {badStopReason}: {repr snap.finishReason}"
  let noStopSnap ← expectSuccess "anthropic absent stop_reason"
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}"
  ensure (noStopSnap.finishReason == none) "anthropic absent stop_reason: finishReason"

  -- Model maps only a string member; absent or non-string is none.
  for badModel in ["1", "null", "[]", "{}"] do
    let body :=
      "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
        "\"model\":" ++ badModel ++ "}"
    let snap ← expectSuccess ("anthropic bad model " ++ badModel) body
    ensure (snap.observedModel == none)
      s!"anthropic bad model {badModel}: {repr snap.observedModel}"
  let noModelSnap ← expectSuccess "anthropic absent model"
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}"
  ensure (noModelSnap.observedModel == none) "anthropic absent model: observedModel"

  -- Usage mapping: explicit zero is distinct from missing, and totalReported stays missing.
  let zeroUsageBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
      "\"usage\":{\"input_tokens\":0,\"output_tokens\":0," ++
      "\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}}"
  let zeroSnap ← expectSuccess "anthropic zero usage" zeroUsageBody
  ensure (zeroSnap.usage.availability == .complete
      && zeroSnap.usage.input == .known 0
      && zeroSnap.usage.output == .known 0
      && zeroSnap.usage.cacheRead == .known 0
      && zeroSnap.usage.cacheWrite == .known 0
      && zeroSnap.usage.totalReported == .missing
      && zeroSnap.usage.reasoning == .missing
      && zeroSnap.usage.derivedTotal == .known 0
      && zeroSnap.usageEventCount == 1)
    s!"anthropic zero usage: {repr zeroSnap.usage}"
  ensure (zeroSnap.usage.input != .missing)
    "anthropic zero usage: known zero compared equal to missing"

  -- Partial usage: missing fields stay missing and derivedTotal requires both counts.
  let partialBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
      "\"usage\":{\"input_tokens\":5}}"
  let partialSnap ← expectSuccess "anthropic partial usage" partialBody
  ensure (partialSnap.usage.availability == .complete
      && partialSnap.usage.input == .known 5
      && partialSnap.usage.output == .missing
      && partialSnap.usage.cacheRead == .missing
      && partialSnap.usage.cacheWrite == .missing
      && partialSnap.usage.totalReported == .missing
      && partialSnap.usage.reasoning == .missing
      && partialSnap.usage.derivedTotal == .missing
      && partialSnap.usageEventCount == 1)
    s!"anthropic partial usage: {repr partialSnap.usage}"

  -- Non-natural usage values are missing, not coerced.
  for badCount in ["-1", "1.5", "1e2", "\"3\"", "null", "true", "[]", "{}"] do
    let body :=
      "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
        "\"usage\":{\"input_tokens\":" ++ badCount ++ ",\"output_tokens\":2}}"
    let snap ← expectSuccess ("anthropic bad usage count " ++ badCount) body
    ensure (snap.usage.availability == .complete
        && snap.usage.input == .missing
        && snap.usage.output == .known 2
        && snap.usage.derivedTotal == .missing
        && snap.usageEventCount == 1)
      s!"anthropic bad usage count {badCount}: {repr snap.usage}"

  -- Present empty usage object is complete with all counts missing.
  let emptyUsageBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
      "\"usage\":{}}"
  let emptyUsageSnap ← expectSuccess "anthropic empty usage object" emptyUsageBody
  ensure (emptyUsageSnap.usage.availability == .complete
      && emptyUsageSnap.usage.input == .missing
      && emptyUsageSnap.usage.output == .missing
      && emptyUsageSnap.usage.totalReported == .missing
      && emptyUsageSnap.usage.cacheRead == .missing
      && emptyUsageSnap.usage.cacheWrite == .missing
      && emptyUsageSnap.usage.reasoning == .missing
      && emptyUsageSnap.usage.derivedTotal == .missing
      && emptyUsageSnap.usageEventCount == 1)
    s!"anthropic empty usage object: {repr emptyUsageSnap.usage}"

  -- Absent or non-object usage is unknown with zero usage events.
  for badUsage in ["null", "[]", "42", "\"synthetic\"", "true"] do
    let body :=
      "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
        "\"usage\":" ++ badUsage ++ "}"
    let snap ← expectSuccess ("anthropic non-object usage " ++ badUsage) body
    ensure (snap.usage == Llm.Usage.UsageReport.empty
        && snap.usage.availability == .unknown
        && snap.usageEventCount == 0)
      s!"anthropic non-object usage {badUsage}: {repr snap.usage}"

  -- Provider error code/type fallback and message non-retention.
  let typeOnlyResult ← expectFiniteOutcome "anthropic error type fallback" 200
    "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"synthetic-message-marker\"}}".toUTF8
    (.providerError none (some "overloaded_error"))
  ensure (typeOnlyResult.snapshot.sawErrorEvent
      && typeOnlyResult.snapshot.errorEventType == some "overloaded_error"
      && typeOnlyResult.snapshot.errorEventCode == none
      && !containsSubstr (reprStr typeOnlyResult) "synthetic-message-marker")
    s!"anthropic error type fallback: {repr typeOnlyResult}"

  let codeOnlyResult ← expectFiniteOutcome "anthropic error code only" 200
    "{\"type\":\"error\",\"error\":{\"code\":\"synthetic_only_code\",\"message\":\"synthetic-message-marker\"}}".toUTF8
    (.providerError none (some "synthetic_only_code"))
  ensure (codeOnlyResult.snapshot.errorEventCode == some "synthetic_only_code"
      && codeOnlyResult.snapshot.errorEventType == none
      && !containsSubstr (reprStr codeOnlyResult) "synthetic-message-marker")
    s!"anthropic error code only: {repr codeOnlyResult}"

  let nonStringCodeResult ← expectFiniteOutcome "anthropic error non-string code" 200
    "{\"type\":\"error\",\"error\":{\"type\":\"fallback_type\",\"code\":7,\"message\":\"synthetic-message-marker\"}}".toUTF8
    (.providerError none (some "fallback_type"))
  ensure (nonStringCodeResult.snapshot.errorEventCode == none
      && nonStringCodeResult.snapshot.errorEventType == some "fallback_type"
      && !containsSubstr (reprStr nonStringCodeResult) "synthetic-message-marker")
    s!"anthropic error non-string code: {repr nonStringCodeResult}"

  let messageOnlyResult ← expectFiniteOutcome "anthropic error message only" 200
    "{\"type\":\"error\",\"error\":{\"message\":\"synthetic-message-marker\"}}".toUTF8
    (.providerError none none)
  ensure (messageOnlyResult.snapshot.sawErrorEvent
      && messageOnlyResult.snapshot.errorEventType == none
      && messageOnlyResult.snapshot.errorEventCode == none
      && !containsSubstr (reprStr messageOnlyResult) "synthetic-message-marker")
    s!"anthropic error message only: {repr messageOnlyResult}"

  -- Error type and code fields are bounded to 256 characters.
  let longCode := String.ofList (List.replicate 300 'c')
  let longCodeBounded := String.ofList (longCode.toList.take 256)
  let longCodeBody :=
    "{\"type\":\"error\",\"error\":{\"code\":\"" ++ longCode ++ "\",\"type\":\"synthetic_type\"}}"
  let longCodeResult ← expectFiniteOutcome "anthropic error code bound" 200
    longCodeBody.toUTF8 (.providerError none (some longCodeBounded))
  ensure (longCodeBounded.length == 256)
    s!"detector control: bounded error code length {longCodeBounded.length}"
  ensure (longCodeResult.snapshot.errorEventCode == some longCodeBounded
      && longCodeResult.snapshot.errorEventType == some "synthetic_type")
    "anthropic error code bound: snapshot code differs"
  let longType := String.ofList (List.replicate 300 't')
  let longTypeBounded := String.ofList (longType.toList.take 256)
  let longTypeBody :=
    "{\"type\":\"error\",\"error\":{\"type\":\"" ++ longType ++ "\"}}"
  let longTypeResult ← expectFiniteOutcome "anthropic error type bound" 200
    longTypeBody.toUTF8 (.providerError none (some longTypeBounded))
  ensure (longTypeResult.snapshot.errorEventType == some longTypeBounded
      && longTypeResult.snapshot.errorEventCode == none)
    "anthropic error type bound: snapshot type differs"

  -- A top-level error object precedes the success shape.
  let precedenceBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
      "\"error\":{\"type\":\"api_error\",\"code\":\"synthetic_precedence\"," ++
      "\"message\":\"synthetic-message-marker\"}}"
  let precedenceResult ← expectFiniteOutcome "anthropic error precedence" 200
    precedenceBody.toUTF8 (.providerError none (some "synthetic_precedence"))
  ensure (precedenceResult.snapshot.sawErrorEvent
      && !containsSubstr (reprStr precedenceResult) "synthetic-message-marker")
    s!"anthropic error precedence: {repr precedenceResult}"

  -- A non-object error member does not count as an error object.
  let nonObjectErrorBody :=
    "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]," ++
      "\"error\":\"synthetic-not-an-object\"}"
  let nonObjectErrorSnap ← expectSuccess "anthropic non-object error member" nonObjectErrorBody
  ensure (!nonObjectErrorSnap.sawErrorEvent
      && nonObjectErrorSnap.errorEventType == none
      && nonObjectErrorSnap.errorEventCode == none)
    "anthropic non-object error member: snapshot error fields"

  -- Non-200 is a status-only provider error: no parse or code extraction.
  let statusErrorResult ← expectFiniteOutcome "anthropic non-200 error fixture" 400 errorBytes
    (.providerError (some 400) none)
  ensure (statusErrorResult.snapshot == Llm.Anthropic.malformedSnapshot errorBytes
      && !statusErrorResult.snapshot.done
      && !statusErrorResult.snapshot.sawErrorEvent
      && statusErrorResult.snapshot.errorEventCode == none
      && statusErrorResult.snapshot.observedBytes == errorBytes.size)
    s!"anthropic non-200 error fixture: snapshot {repr statusErrorResult.snapshot}"
  let statusMalformedResult ← expectFiniteOutcome "anthropic non-200 malformed body" 500
    "not json".toUTF8 (.providerError (some 500) none)
  ensure (statusMalformedResult.snapshot ==
      Llm.Anthropic.malformedSnapshot "not json".toUTF8)
    s!"anthropic non-200 malformed body: snapshot {repr statusMalformedResult.snapshot}"
  let statusSuccessShapeResult ← expectFiniteOutcome "anthropic non-200 success body" 201
    textBytes (.providerError (some 201) none)
  ensure (statusSuccessShapeResult.snapshot == Llm.Anthropic.malformedSnapshot textBytes)
    "anthropic non-200 success body: snapshot not malformed"

  -- 200 malformed, empty, invalid and non-object bodies.
  expectMalformed "anthropic empty 200 body" ""
  expectMalformed "anthropic invalid 200 body" "not json"
  expectMalformed "anthropic truncated 200 body" "{"
  expectMalformed "anthropic trailing 200 body"
    (inlineTextBody ++ " {}")
  expectMalformed "anthropic array 200 body" "[]"
  expectMalformed "anthropic string 200 body" "\"synthetic\""
  expectMalformed "anthropic null 200 body" "null"
  expectMalformed "anthropic duplicate key 200 body"
    ("{\"type\":\"message\",\"\\u0074ype\":\"message\"," ++
      "\"content\":[{\"type\":\"text\",\"text\":\"synthetic\"}]}")
  let emptyResult ← expectFiniteOutcome "anthropic empty body check" 200 "".toUTF8
    .malformedStream
  ensure (emptyResult.snapshot == Llm.Anthropic.malformedSnapshot "".toUTF8
      && emptyResult.snapshot.observedBytes == 0)
    "anthropic empty body: snapshot"

  -- parseFiniteSnapshot returns the strict JSON error on parse/root failure.
  expectRefusal "parseFiniteSnapshot invalid json"
    (Llm.Anthropic.parseFiniteSnapshot "{".toUTF8) .invalidJson none
  expectRefusal "parseFiniteSnapshot duplicate key"
    (Llm.Anthropic.parseFiniteSnapshot
      "{\"type\":\"message\",\"\\u0074ype\":\"message\"}".toUTF8)
    .duplicateJsonKey none
  expectRefusal "parseFiniteSnapshot non-object root"
    (Llm.Anthropic.parseFiniteSnapshot "[]".toUTF8) .invalidBody none

  -- parseFiniteSnapshot returns a snapshot regardless of success-shape validity.
  let errorSnapshot ← expectOk "parseFiniteSnapshot error fixture"
    (Llm.Anthropic.parseFiniteSnapshot errorBytes)
  ensure (errorSnapshot == errorSnap)
    s!"parseFiniteSnapshot error fixture differs: {repr errorSnapshot}"
  let shapeInvalidBody :=
    "{\"model\":\"claude-syn-snapshot\",\"stop_reason\":\"end_turn\"," ++
      "\"usage\":{\"input_tokens\":3,\"output_tokens\":4}}"
  let shapeInvalidSnapshot ← expectOk "parseFiniteSnapshot shape-invalid body"
    (Llm.Anthropic.parseFiniteSnapshot shapeInvalidBody.toUTF8)
  ensure (shapeInvalidSnapshot.done && shapeInvalidSnapshot.jsonEventCount == 1
      && shapeInvalidSnapshot.observedModel == some "claude-syn-snapshot"
      && shapeInvalidSnapshot.finishReason == some "end_turn"
      && shapeInvalidSnapshot.usage.availability == .complete
      && shapeInvalidSnapshot.usage.input == .known 3
      && shapeInvalidSnapshot.usage.output == .known 4
      && shapeInvalidSnapshot.usage.derivedTotal == .known 7)
    s!"parseFiniteSnapshot shape-invalid snapshot: {repr shapeInvalidSnapshot}"
  expectMalformed "anthropic shape-invalid classify" shapeInvalidBody

  -- DeepSeek and OpenAI finite classification behavior is unchanged.
  let openAIFiniteBody :=
    "{\"model\":\"gpt-syn-chat\",\"choices\":[{\"message\":{\"role\":\"assistant\"," ++
      "\"content\":\"synthetic\"},\"finish_reason\":\"stop\"}]," ++
      "\"usage\":{\"prompt_tokens\":2,\"completion_tokens\":1,\"total_tokens\":3}}"
  let openAIFinite := Llm.OpenAI.classifyFinite 200 openAIFiniteBody.toUTF8
  ensure (openAIFinite.outcome == .success
      && openAIFinite.snapshot.observedModel == some "gpt-syn-chat"
      && openAIFinite.snapshot.finishReason == some "stop"
      && openAIFinite.snapshot.usage.input == .known 2
      && openAIFinite.snapshot.usage.output == .known 1
      && openAIFinite.snapshot.usage.totalReported == .known 3)
    s!"openai finite control changed: {repr openAIFinite}"
  let openAIStatus := Llm.OpenAI.classifyFinite 503 openAIFiniteBody.toUTF8
  ensure (openAIStatus.outcome == .providerError (some 503) none
      && !openAIStatus.snapshot.done)
    s!"openai finite status control changed: {repr openAIStatus}"
  let deepSeekFiniteBody :=
    "{\"model\":\"deepseek-chat\",\"choices\":[{\"message\":{\"role\":\"assistant\"," ++
      "\"content\":\"synthetic\"},\"finish_reason\":\"length\"}]," ++
      "\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2,\"total_tokens\":7}}"
  let deepSeekFinite := Llm.DeepSeek.classifyFinite 200 deepSeekFiniteBody.toUTF8
  ensure (deepSeekFinite.outcome == .success
      && deepSeekFinite.snapshot.observedModel == some "deepseek-chat"
      && deepSeekFinite.snapshot.finishReason == some "length"
      && deepSeekFinite.snapshot.usage.input == .known 5
      && deepSeekFinite.snapshot.usage.output == .known 2
      && deepSeekFinite.snapshot.usage.totalReported == .known 7)
    s!"deepseek finite control changed: {repr deepSeekFinite}"
  let deepSeekStatus := Llm.DeepSeek.classifyFinite 500 deepSeekFiniteBody.toUTF8
  ensure (deepSeekStatus.outcome == .providerError (some 500) none
      && !deepSeekStatus.snapshot.done)
    s!"deepseek finite status control changed: {repr deepSeekStatus}"

  IO.println "anthropic_messages_check: PASS"
