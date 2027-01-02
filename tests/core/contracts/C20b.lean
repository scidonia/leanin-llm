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

def requireProvider (name : String) : IO ProviderId :=
  expectOk s!"provider {name}" (ProviderId.ofString name)

def main : IO Unit := do
  let anthropic ← requireProvider "anthropic"
  ensure (ProviderId.value anthropic == "anthropic")
    "anthropic provider wire name"
  let openAI ← requireProvider "openai"
  let unknown ← requireProvider "other"

  let omittedBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":16,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic anthropic planning prompt\"}]}"

  -- 1. Public admission and registry lookup by (provider, operation, requestedModel).
  let admitted ← expectOk "anthropic admission"
    (Llm.Request.admit RequestLimits.default {
      provider := anthropic
      operation := .messages
      body := omittedBody.toUTF8
      nativeHeaders := []
    })
  let admittedSummary := Llm.Request.summary admitted
  ensure (admittedSummary.provider == anthropic)
    "anthropic summary provider differs from ProviderId.ofString value"
  ensure (ProviderId.value admittedSummary.provider == "anthropic")
    s!"anthropic summary provider wire name {ProviderId.value admittedSummary.provider}"
  ensure (admittedSummary.operation == .messages)
    s!"anthropic summary operation {repr admittedSummary.operation}"
  ensure (admittedSummary.requestedModel == "claude-syn-messages")
    s!"anthropic summary requestedModel {repr admittedSummary.requestedModel}"
  ensure (admittedSummary.mode == .finite)
    s!"anthropic summary mode {repr admittedSummary.mode}"
  ensure (admittedSummary.bodyBytesCount == omittedBody.toUTF8.size)
    s!"anthropic summary bodyBytesCount {admittedSummary.bodyBytesCount}"
  ensure (admittedSummary.nativeHeaderCount == 0)
    s!"anthropic summary nativeHeaderCount {admittedSummary.nativeHeaderCount}"

  let anthropicOrigin ← expectOk "anthropic origin"
    (Origin.ofString "https://anthropic.synthetic.invalid:8443")
  let deepSeekOrigin ← expectOk "deepseek origin"
    (Origin.ofString "https://deepseek.synthetic.invalid")
  let openAIOrigin ← expectOk "openai origin"
    (Origin.ofString "https://openai.synthetic.invalid")
  let anthropicRef ← expectOk "anthropic credential ref"
    (CredentialRef.ofString "env:ANTHROPIC_SYN_KEY")
  let deepSeekRef ← expectOk "deepseek credential ref"
    (CredentialRef.ofString "env:DEEPSEEK_SYN_KEY")
  let openAICredRef ← expectOk "openai credential ref"
    (CredentialRef.ofString "env:OPENAI_SYN_KEY")

  let baseDeploymentId ← expectOk "anthropic deployment id"
    (DeploymentId.ofString "deploy-anthropic-syn")
  let baseDeployment : Deployment := {
    id := baseDeploymentId
    provider := anthropic
    operation := .messages
    requestedModel := "claude-syn-messages"
    upstreamModel := none
    origin := anthropicOrigin
    apiVersion := some "2023-syn-06-01"
    betaVersion := none
    credentialRef := anthropicRef
    usageRole := .owner
  }

  let providerDecoyId ← expectOk "provider decoy id"
    (DeploymentId.ofString "deploy-deepseek-decoy")
  let providerDecoy : Deployment := {
    id := providerDecoyId
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "claude-syn-messages"
    upstreamModel := none
    origin := deepSeekOrigin
    apiVersion := none
    betaVersion := none
    credentialRef := deepSeekRef
    usageRole := .owner
  }
  let operationDecoyId ← expectOk "operation decoy id"
    (DeploymentId.ofString "deploy-anthropic-op-decoy")
  let operationDecoy : Deployment := {
    id := operationDecoyId
    provider := anthropic
    operation := .chatCompletions
    requestedModel := "claude-syn-messages"
    upstreamModel := none
    origin := anthropicOrigin
    apiVersion := some "2023-syn-06-01"
    betaVersion := none
    credentialRef := anthropicRef
    usageRole := .owner
  }
  let modelDecoyId ← expectOk "model decoy id"
    (DeploymentId.ofString "deploy-anthropic-model-decoy")
  let modelDecoy : Deployment := {
    id := modelDecoyId
    provider := anthropic
    operation := .messages
    requestedModel := "claude-syn-other"
    upstreamModel := none
    origin := anthropicOrigin
    apiVersion := some "2023-syn-06-01"
    betaVersion := none
    credentialRef := anthropicRef
    usageRole := .owner
  }
  let decoys : List Deployment := [providerDecoy, operationDecoy, modelDecoy]
  let decoyRegistry ← expectOk "decoy registry"
    (DeploymentRegistry.ofList decoys)
  let registry ← expectOk "anthropic registry"
    (DeploymentRegistry.ofList (baseDeployment :: decoys))

  let plan ← expectOk "anthropic plan" (Llm.Request.plan registry admitted)
  let planSummaryValue := Llm.Request.planSummary plan
  ensure (planSummaryValue == admittedSummary)
    s!"anthropic plan summary mismatch: {repr planSummaryValue}"
  ensure (planSummaryValue.provider == anthropic)
    "anthropic plan summary provider"
  ensure (planSummaryValue.operation == .messages)
    "anthropic plan summary operation"
  ensure (planSummaryValue.requestedModel == "claude-syn-messages")
    "anthropic plan summary requested model"
  ensure (planSummaryValue.mode == .finite)
    "anthropic plan summary mode"
  ensure (planSummaryValue.bodyBytesCount == omittedBody.toUTF8.size)
    "anthropic plan summary body byte count"
  ensure (planSummaryValue.nativeHeaderCount == 0)
    "anthropic plan summary native header count"
  ensure (DeploymentId.value (Llm.Request.planDeploymentId plan) == "deploy-anthropic-syn")
    s!"anthropic plan deployment id {DeploymentId.value (Llm.Request.planDeploymentId plan)}"
  ensure (Llm.Request.planRequestedModel plan == "claude-syn-messages")
    "anthropic plan requested model"
  ensure (Llm.Request.planUpstreamModel plan == "claude-syn-messages")
    "anthropic plan upstream model resolves absent upstreamModel to requestedModel"
  ensure (Llm.Request.planMode plan == .finite)
    "anthropic plan mode"
  ensure (Llm.Request.planUsageRole plan == .owner)
    "anthropic plan usage role"
  ensure (Llm.Request.planBodyBytesCount plan == omittedBody.toUTF8.size)
    "anthropic plan body byte count"
  ensure (Origin.render (Llm.Request.planOrigin plan) ==
      "https://anthropic.synthetic.invalid:8443")
    "anthropic plan origin"
  ensure (Llm.Request.planApiVersion plan == some "2023-syn-06-01")
    "anthropic plan apiVersion"
  ensure (Llm.Request.planBetaVersion plan == none)
    "anthropic plan betaVersion default"
  ensure (credentialRefLabel (Llm.Request.planCredentialRef plan) == "env:ANTHROPIC_SYN_KEY")
    "anthropic plan credential ref"

  -- 2. Planning refusals.
  expectRefusal "anthropic missing deployment"
    (Llm.Request.plan decoyRegistry admitted)
    .deploymentNotFound none

  let rewriteId ← expectOk "anthropic rewrite deployment id"
    (DeploymentId.ofString "deploy-anthropic-rewrite")
  let rewriteDeployment : Deployment := {
    baseDeployment with
    id := rewriteId
    upstreamModel := some "claude-syn-rewritten"
  }
  ensure ("claude-syn-rewritten" != "claude-syn-messages")
    "model rewrite control: rewrite target equals requested model"
  let rewriteRegistry ← expectOk "anthropic rewrite registry"
    (DeploymentRegistry.ofList [rewriteDeployment])
  expectRefusal "anthropic model rewrite"
    (Llm.Request.plan rewriteRegistry admitted)
    .modelRewriteUnsupported none

  let noVersionId ← expectOk "anthropic no-version deployment id"
    (DeploymentId.ofString "deploy-anthropic-noversion")
  let noVersionDeployment : Deployment := {
    baseDeployment with
    id := noVersionId
    apiVersion := none
  }
  let noVersionRegistry ← expectOk "anthropic no-version registry"
    (DeploymentRegistry.ofList [noVersionDeployment])
  expectRefusal "anthropic missing apiVersion"
    (Llm.Request.plan noVersionRegistry admitted)
    .invalidApiVersion (some "apiVersion")

  let betaSpaceDeployment : Deployment := {
    baseDeployment with
    betaVersion := some "beta with space"
  }
  expectRefusal "anthropic invalid betaVersion space"
    (DeploymentRegistry.ofList [betaSpaceDeployment])
    .invalidApiVersion (some "betaVersion")
  let betaEmptyDeployment : Deployment := {
    baseDeployment with
    betaVersion := some ""
  }
  expectRefusal "anthropic invalid betaVersion empty"
    (DeploymentRegistry.ofList [betaEmptyDeployment])
    .invalidApiVersion (some "betaVersion")
  let betaLongDeployment : Deployment := {
    baseDeployment with
    betaVersion := some (String.ofList (List.replicate 65 'b'))
  }
  expectRefusal "anthropic invalid betaVersion over-bound"
    (DeploymentRegistry.ofList [betaLongDeployment])
    .invalidApiVersion (some "betaVersion")
  let _ ← expectOk "anthropic valid betaVersion none control"
    (DeploymentRegistry.ofList [baseDeployment])
  let betaControlDeployment : Deployment := {
    baseDeployment with
    betaVersion := some "beta-syn-1"
  }
  let _ ← expectOk "anthropic valid betaVersion configured control"
    (DeploymentRegistry.ofList [betaControlDeployment])

  -- 3. Prepared upstream with beta absent (finite mode).
  let rawKey := "synth-anthropic-key-123"
  let upstream ← expectOk "anthropic upstream"
    (Llm.Request.buildPreparedUpstream plan rawKey)
  ensure (Llm.Request.method upstream == "POST")
    s!"anthropic upstream method {Llm.Request.method upstream}"
  ensure (Llm.Request.origin upstream == "https://anthropic.synthetic.invalid:8443")
    s!"anthropic upstream origin {Llm.Request.origin upstream}"
  ensure (Llm.Request.path upstream == "/v1/messages")
    s!"anthropic upstream path {Llm.Request.path upstream}"
  ensure (Llm.Request.query upstream == none)
    "anthropic upstream query"
  ensure (Llm.Request.bodyBytes upstream == omittedBody.toUTF8)
    "anthropic upstream body bytes changed"
  let omittedLength := toString omittedBody.toUTF8.size
  let expectedHeaders6 : List (String × String) := [
    ("Host", "anthropic.synthetic.invalid:8443"),
    ("x-api-key", rawKey),
    ("anthropic-version", "2023-syn-06-01"),
    ("Content-Type", "application/json"),
    ("Content-Length", omittedLength),
    ("Accept", "application/json")
  ]
  ensure (Llm.Request.headers upstream == expectedHeaders6)
    s!"anthropic upstream headers: {repr (Llm.Request.headers upstream)}"
  ensure ((Llm.Request.headers upstream).length == 6)
    s!"anthropic upstream header count {(Llm.Request.headers upstream).length}"
  let names6 := (Llm.Request.headers upstream).map (fun (name, _) => name)
  ensure (names6 == ["Host", "x-api-key", "anthropic-version", "Content-Type",
      "Content-Length", "Accept"])
    s!"anthropic upstream header names: {repr names6}"
  ensure (!names6.contains "Authorization")
    "anthropic upstream emitted Authorization"
  ensure ((Llm.Request.headers upstream)[1]? == some ("x-api-key", rawKey))
    "anthropic x-api-key header does not carry the raw credential"
  ensure (!containsSubstr
      s!"{repr ((Llm.Request.headers upstream).map (fun (_, value) => value))}"
      ("Bearer " ++ rawKey))
    "anthropic upstream credential carries a Bearer prefix"

  -- 4. Prepared upstream with configured beta.
  let betaId ← expectOk "anthropic beta deployment id"
    (DeploymentId.ofString "deploy-anthropic-beta")
  let betaDeployment : Deployment := {
    baseDeployment with
    id := betaId
    betaVersion := some "beta-syn-1"
  }
  let betaRegistry ← expectOk "anthropic beta registry"
    (DeploymentRegistry.ofList [betaDeployment])
  let betaPlan ← expectOk "anthropic beta plan"
    (Llm.Request.plan betaRegistry admitted)
  ensure (Llm.Request.planBetaVersion betaPlan == some "beta-syn-1")
    "anthropic beta plan betaVersion"
  let betaUpstream ← expectOk "anthropic beta upstream"
    (Llm.Request.buildPreparedUpstream betaPlan rawKey)
  ensure (Llm.Request.path betaUpstream == "/v1/messages")
    "anthropic beta upstream path"
  ensure (Llm.Request.query betaUpstream == none)
    "anthropic beta upstream query"
  let expectedHeaders7 : List (String × String) := [
    ("Host", "anthropic.synthetic.invalid:8443"),
    ("x-api-key", rawKey),
    ("anthropic-version", "2023-syn-06-01"),
    ("anthropic-beta", "beta-syn-1"),
    ("Content-Type", "application/json"),
    ("Content-Length", omittedLength),
    ("Accept", "application/json")
  ]
  ensure (Llm.Request.headers betaUpstream == expectedHeaders7)
    s!"anthropic beta headers: {repr (Llm.Request.headers betaUpstream)}"
  ensure ((Llm.Request.headers betaUpstream).length == 7)
    s!"anthropic beta header count {(Llm.Request.headers betaUpstream).length}"
  let names7 := (Llm.Request.headers betaUpstream).map (fun (name, _) => name)
  ensure (names7 == ["Host", "x-api-key", "anthropic-version", "anthropic-beta",
      "Content-Type", "Content-Length", "Accept"])
    s!"anthropic beta header names: {repr names7}"
  ensure ((Llm.Request.headers betaUpstream)[3]? == some ("anthropic-beta", "beta-syn-1"))
    "anthropic beta header is not at position 4"
  ensure (!names7.contains "Authorization")
    "anthropic beta upstream emitted Authorization"

  -- 5. Finite vs stream Accept.
  let streamBody :=
    "{\"stream\":true,\"model\":\"claude-syn-stream\",\"max_tokens\":1,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic anthropic stream prompt\"}]}"
  let streamRequest ← expectOk "anthropic stream admission"
    (Llm.Request.admit RequestLimits.default {
      provider := anthropic
      operation := .messages
      body := streamBody.toUTF8
      nativeHeaders := []
    })
  let streamId ← expectOk "anthropic stream deployment id"
    (DeploymentId.ofString "deploy-anthropic-stream")
  let streamDeployment : Deployment := {
    baseDeployment with
    id := streamId
    requestedModel := "claude-syn-stream"
  }
  let streamRegistry ← expectOk "anthropic stream registry"
    (DeploymentRegistry.ofList [streamDeployment])
  let streamPlan ← expectOk "anthropic stream plan"
    (Llm.Request.plan streamRegistry streamRequest)
  ensure (Llm.Request.planMode streamPlan == .stream)
    "anthropic stream plan mode"
  let streamUpstream ← expectOk "anthropic stream upstream"
    (Llm.Request.buildPreparedUpstream streamPlan rawKey)
  ensure (Llm.Request.path streamUpstream == "/v1/messages")
    "anthropic stream upstream path"
  ensure (Llm.Request.query streamUpstream == none)
    "anthropic stream upstream query"
  ensure (Llm.Request.headers streamUpstream == [
    ("Host", "anthropic.synthetic.invalid:8443"),
    ("x-api-key", rawKey),
    ("anthropic-version", "2023-syn-06-01"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString streamBody.toUTF8.size),
    ("Accept", "text/event-stream")
  ]) s!"anthropic stream headers: {repr (Llm.Request.headers streamUpstream)}"
  ensure (((Llm.Request.headers streamUpstream).map (fun (name, _) => name)).contains
      "Authorization" == false)
    "anthropic stream upstream emitted Authorization"

  -- 6. Sealed body bytes with UTF-8 and trailing whitespace.
  let exactBody :=
    "{\"model\":\"claude-syn-messages\",\"max_tokens\":64,\"messages\":[{\"role\":\"user\",\"content\":\"héllo-😀\"}]} \t\r\n"
  ensure (containsSubstr exactBody "héllo-😀")
    "anthropic exact body control lacks UTF-8 text"
  ensure (exactBody.endsWith " \t\r\n")
    "anthropic exact body control lacks trailing whitespace bytes"
  let exactRequest ← expectOk "anthropic exact admission"
    (Llm.Request.admit RequestLimits.default {
      provider := anthropic
      operation := .messages
      body := exactBody.toUTF8
      nativeHeaders := []
    })
  let exactPlan ← expectOk "anthropic exact plan"
    (Llm.Request.plan registry exactRequest)
  let exactUpstream ← expectOk "anthropic exact upstream"
    (Llm.Request.buildPreparedUpstream exactPlan rawKey)
  ensure (Llm.Request.planBodyBytesCount exactPlan == exactBody.toUTF8.size)
    s!"anthropic exact plan bodyBytesCount {Llm.Request.planBodyBytesCount exactPlan}, expected {exactBody.toUTF8.size}"
  ensure (Llm.Request.bodyBytes exactUpstream == exactBody.toUTF8)
    "anthropic exact upstream body bytes changed"
  ensure (Llm.Request.headers exactUpstream == [
    ("Host", "anthropic.synthetic.invalid:8443"),
    ("x-api-key", rawKey),
    ("anthropic-version", "2023-syn-06-01"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString exactBody.toUTF8.size),
    ("Accept", "application/json")
  ]) s!"anthropic exact headers: {repr (Llm.Request.headers exactUpstream)}"

  -- 7. Direct-builder credential validation.
  for badCredential in ["", "has space", "Bearer " ++ rawKey, "line\nkey"] do
    expectRefusal s!"anthropic credential rejected {repr badCredential}"
      (Llm.Request.buildPreparedUpstream plan badCredential)
      .invalidCredential none
  let longKey := String.ofList (List.replicate 9000 'a')
  expectRefusal "anthropic over-bound raw key"
    (Llm.Request.buildPreparedUpstream plan longKey)
    .invalidHeaderValue (some "x-api-key")

  -- 8. Unsupported Anthropic operation / other-provider refusals at admission.
  expectRefusal "anthropic unsupported chatCompletions operation"
    (Llm.Request.admit RequestLimits.default {
      provider := anthropic
      operation := .chatCompletions
      body := "not json".toUTF8
      nativeHeaders := []
    })
    .unsupportedParameter (some "operation")
  expectRefusal "anthropic unsupported responses operation"
    (Llm.Request.admit RequestLimits.default {
      provider := anthropic
      operation := .responses
      body := "not json".toUTF8
      nativeHeaders := []
    })
    .unsupportedParameter (some "operation")
  expectRefusal "other provider messages"
    (Llm.Request.admit RequestLimits.default {
      provider := unknown
      operation := .messages
      body := "not json".toUTF8
      nativeHeaders := []
    })
    .unsupportedParameter (some "provider")

  -- 9. Unchanged DeepSeek and OpenAI planning/prepared-upstream controls.
  let dsBody :=
    "{\"model\":\"deepseek-plan-syn\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic provider counterexample prompt\"}]}"
  let dsRequest ← expectOk "deepseek admission"
    (Llm.Request.admit RequestLimits.default {
      provider := ProviderId.deepSeek
      operation := .chatCompletions
      body := dsBody.toUTF8
      nativeHeaders := []
    })
  let dsId ← expectOk "deepseek deployment id"
    (DeploymentId.ofString "deploy-deepseek-syn")
  let dsDeployment : Deployment := {
    id := dsId
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "deepseek-plan-syn"
    upstreamModel := none
    origin := deepSeekOrigin
    apiVersion := none
    betaVersion := none
    credentialRef := deepSeekRef
    usageRole := .owner
  }
  let dsRegistry ← expectOk "deepseek registry"
    (DeploymentRegistry.ofList [dsDeployment])
  let dsPlan ← expectOk "deepseek plan"
    (Llm.Request.plan dsRegistry dsRequest)
  ensure (Llm.Request.planUpstreamModel dsPlan == "deepseek-plan-syn")
    "deepseek plan upstream model"
  ensure (Llm.Request.planApiVersion dsPlan == none)
    "deepseek plan apiVersion"
  ensure (Llm.Request.planMode dsPlan == .finite)
    "deepseek plan mode"
  let dsCred ← expectOk "deepseek credential"
    (Llm.DeepSeek.Credential.ofSecret "synthetic-deepseek-secret")
  ensure (Llm.DeepSeek.Credential.authorizationHeaderValue dsCred ==
      "Bearer synthetic-deepseek-secret")
    "deepseek credential authorization header value"
  let dsBearer := Llm.DeepSeek.Credential.authorizationHeaderValue dsCred
  let dsUpstream ← expectOk "deepseek upstream"
    (Llm.Request.buildPreparedUpstream dsPlan dsBearer)
  ensure (Llm.Request.method dsUpstream == "POST")
    "deepseek upstream method"
  ensure (Llm.Request.origin dsUpstream == "https://deepseek.synthetic.invalid")
    "deepseek upstream origin"
  ensure (Llm.Request.path dsUpstream == "/chat/completions")
    "deepseek upstream path"
  ensure (Llm.Request.query dsUpstream == none)
    "deepseek upstream query"
  ensure (Llm.Request.bodyBytes dsUpstream == dsBody.toUTF8)
    "deepseek upstream body bytes"
  ensure (Llm.Request.headers dsUpstream == [
    ("Host", "deepseek.synthetic.invalid"),
    ("Authorization", "Bearer synthetic-deepseek-secret"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString dsBody.toUTF8.size),
    ("Accept", "application/json")
  ]) s!"deepseek headers: {repr (Llm.Request.headers dsUpstream)}"

  let dsStreamBody :=
    "{\"model\":\"deepseek-plan-syn\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic provider counterexample prompt\"}]}"
  let dsStreamRequest ← expectOk "deepseek stream admission"
    (Llm.Request.admit RequestLimits.default {
      provider := ProviderId.deepSeek
      operation := .chatCompletions
      body := dsStreamBody.toUTF8
      nativeHeaders := []
    })
  let dsStreamPlan ← expectOk "deepseek stream plan"
    (Llm.Request.plan dsRegistry dsStreamRequest)
  ensure (Llm.Request.planMode dsStreamPlan == .stream)
    "deepseek stream plan mode"
  let dsStreamUpstream ← expectOk "deepseek stream upstream"
    (Llm.Request.buildPreparedUpstream dsStreamPlan dsBearer)
  ensure (Llm.Request.method dsStreamUpstream == "POST"
      && Llm.Request.origin dsStreamUpstream == "https://deepseek.synthetic.invalid"
      && Llm.Request.path dsStreamUpstream == "/chat/completions"
      && Llm.Request.query dsStreamUpstream == none)
    "deepseek stream upstream shape"
  ensure (Llm.Request.bodyBytes dsStreamUpstream == dsStreamBody.toUTF8)
    "deepseek stream upstream body bytes"
  ensure (Llm.Request.headers dsStreamUpstream == [
    ("Host", "deepseek.synthetic.invalid"),
    ("Authorization", "Bearer synthetic-deepseek-secret"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString dsStreamBody.toUTF8.size),
    ("Accept", "text/event-stream")
  ]) s!"deepseek stream headers: {repr (Llm.Request.headers dsStreamUpstream)}"
  expectRefusal "deepseek raw key control"
    (Llm.Request.buildPreparedUpstream dsPlan "synthetic-deepseek-secret")
    .invalidCredential none

  let oaChatBody :=
    "{\"model\":\"gpt-syn-chat-plan\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic provider counterexample prompt\"}]}"
  let oaChatRequest ← expectOk "openai chat admission"
    (Llm.Request.admit RequestLimits.default {
      provider := openAI
      operation := .chatCompletions
      body := oaChatBody.toUTF8
      nativeHeaders := []
    })
  let oaChatId ← expectOk "openai chat deployment id"
    (DeploymentId.ofString "deploy-openai-chat-syn")
  let oaChatDeployment : Deployment := {
    id := oaChatId
    provider := openAI
    operation := .chatCompletions
    requestedModel := "gpt-syn-chat-plan"
    upstreamModel := none
    origin := openAIOrigin
    apiVersion := none
    betaVersion := none
    credentialRef := openAICredRef
    usageRole := .owner
  }
  let oaChatRegistry ← expectOk "openai chat registry"
    (DeploymentRegistry.ofList [oaChatDeployment])
  let oaChatPlan ← expectOk "openai chat plan"
    (Llm.Request.plan oaChatRegistry oaChatRequest)
  ensure (Llm.Request.planApiVersion oaChatPlan == none)
    "openai chat plan apiVersion"
  let oaCred ← expectOk "openai credential"
    (Llm.OpenAI.Credential.ofSecret "synthetic-openai-secret")
  ensure (Llm.OpenAI.Credential.authorizationHeaderValue oaCred ==
      "Bearer synthetic-openai-secret")
    "openai credential authorization header value"
  let oaBearer := Llm.OpenAI.Credential.authorizationHeaderValue oaCred
  let oaChatUpstream ← expectOk "openai chat upstream"
    (Llm.Request.buildPreparedUpstream oaChatPlan oaBearer)
  ensure (Llm.Request.path oaChatUpstream == "/v1/chat/completions")
    "openai chat upstream path"
  ensure (Llm.Request.query oaChatUpstream == none)
    "openai chat upstream query"
  ensure (Llm.Request.bodyBytes oaChatUpstream == oaChatBody.toUTF8)
    "openai chat upstream body bytes"
  ensure (Llm.Request.headers oaChatUpstream == [
    ("Host", "openai.synthetic.invalid"),
    ("Authorization", "Bearer synthetic-openai-secret"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString oaChatBody.toUTF8.size),
    ("Accept", "application/json")
  ]) s!"openai chat headers: {repr (Llm.Request.headers oaChatUpstream)}"

  let oaResponsesBody :=
    "{\"model\":\"gpt-syn-responses-plan\",\"input\":\"synthetic prompt\"}"
  let oaResponsesRequest ← expectOk "openai responses admission"
    (Llm.Request.admit RequestLimits.default {
      provider := openAI
      operation := .responses
      body := oaResponsesBody.toUTF8
      nativeHeaders := []
    })
  let oaResponsesId ← expectOk "openai responses deployment id"
    (DeploymentId.ofString "deploy-openai-responses-syn")
  let oaResponsesDeployment : Deployment := {
    id := oaResponsesId
    provider := openAI
    operation := .responses
    requestedModel := "gpt-syn-responses-plan"
    upstreamModel := none
    origin := openAIOrigin
    apiVersion := none
    betaVersion := none
    credentialRef := openAICredRef
    usageRole := .owner
  }
  let oaResponsesRegistry ← expectOk "openai responses registry"
    (DeploymentRegistry.ofList [oaResponsesDeployment])
  let oaResponsesPlan ← expectOk "openai responses plan"
    (Llm.Request.plan oaResponsesRegistry oaResponsesRequest)
  ensure (Llm.Request.planApiVersion oaResponsesPlan == none)
    "openai responses plan apiVersion"
  let oaResponsesUpstream ← expectOk "openai responses upstream"
    (Llm.Request.buildPreparedUpstream oaResponsesPlan oaBearer)
  ensure (Llm.Request.path oaResponsesUpstream == "/v1/responses")
    "openai responses upstream path"
  ensure (Llm.Request.query oaResponsesUpstream == none)
    "openai responses upstream query"
  ensure (Llm.Request.bodyBytes oaResponsesUpstream == oaResponsesBody.toUTF8)
    "openai responses upstream body bytes"
  ensure (Llm.Request.headers oaResponsesUpstream == [
    ("Host", "openai.synthetic.invalid"),
    ("Authorization", "Bearer synthetic-openai-secret"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString oaResponsesBody.toUTF8.size),
    ("Accept", "application/json")
  ]) s!"openai responses headers: {repr (Llm.Request.headers oaResponsesUpstream)}"

  IO.println "C20b: PASS"
