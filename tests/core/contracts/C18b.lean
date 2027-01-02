import Llm

open Llm.Error
open Llm.Limits
open Llm.Deployment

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
  | .error e =>
      throw <| IO.userError
        s!"{name}: expected ok, got {e.code.wireName} param {repr e.param}"

def expectRefusal {α : Type} (name : String) (res : Except Error α)
    (code : ErrorCode) (param : Option String) : IO Unit := do
  match res with
  | .ok _ => throw <| IO.userError s!"{name}: expected {code.wireName}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected {code.wireName}, got {e.code.wireName}"
      ensure (e.param == param)
        s!"{name}: expected param {repr param}, got {repr e.param}"

def mkDeployment (idName : String) (provider : ProviderId) (operation : Operation)
    (requestedModel : String) (upstreamModel : Option String) (originName : String)
    (credentialRefName : String) (apiVersion : Option String) : IO Deployment := do
  let id ← expectOk s!"deployment id {idName}" (DeploymentId.ofString idName)
  let origin ← expectOk s!"origin {originName}" (Origin.ofString originName)
  let credentialRef ← expectOk s!"credential ref {credentialRefName}"
    (CredentialRef.ofString credentialRefName)
  pure {
    id := id
    provider := provider
    operation := operation
    requestedModel := requestedModel
    upstreamModel := upstreamModel
    origin := origin
    apiVersion := apiVersion
    credentialRef := credentialRef
    usageRole := .owner
  }

def admitExcept (provider : ProviderId) (operation : Operation) (body : ByteArray) :
    Except Error Llm.Request.ValidatedRequest :=
  Llm.Request.admit RequestLimits.default {
    provider := provider
    operation := operation
    body := body
    nativeHeaders := []
  }

def admitNamed (name : String) (provider : ProviderId) (operation : Operation)
    (body : ByteArray) : IO Llm.Request.ValidatedRequest := do
  expectOk name (admitExcept provider operation body)

def acceptFor (mode : Mode) : String :=
  match mode with
  | .finite => "application/json"
  | .stream => "text/event-stream"

def expectedHeaders (host authorization : String) (bodySize : Nat) (mode : Mode) :
    List (String × String) := [
  ("Host", host),
  ("Authorization", authorization),
  ("Content-Type", "application/json"),
  ("Content-Length", toString bodySize),
  ("Accept", acceptFor mode)
]

def checkPrepared (name : String) (prepared : Llm.Request.UpstreamRequest)
    (deploymentOrigin host path authorization : String) (bodyBytes : ByteArray)
    (mode : Mode) : IO Unit := do
  ensure (Llm.Request.method prepared == "POST")
    s!"{name}: method {repr (Llm.Request.method prepared)}, expected POST"
  ensure (Llm.Request.origin prepared == deploymentOrigin)
    s!"{name}: origin {repr (Llm.Request.origin prepared)}, expected {repr deploymentOrigin}"
  ensure (Llm.Request.origin prepared == "https://" ++ host)
    s!"{name}: origin {repr (Llm.Request.origin prepared)} does not match host {repr host}"
  ensure (Llm.Request.path prepared == path)
    s!"{name}: path {repr (Llm.Request.path prepared)}, expected {repr path}"
  ensure (Llm.Request.query prepared == none)
    s!"{name}: query {repr (Llm.Request.query prepared)}, expected none"
  let headers := Llm.Request.headers prepared
  let expected := expectedHeaders host authorization bodyBytes.size mode
  ensure (headers == expected)
    s!"{name}: headers {repr headers}, expected {repr expected}"
  ensure (Llm.Request.bodyBytes prepared == bodyBytes)
    s!"{name}: prepared body bytes differ from admitted input bytes"

def checkResponsesPlan (name : String) (plan : Llm.Request.ExchangePlan)
    (deployment : Deployment) (admittedSummary : Llm.Request.RequestSummary)
    (expectedModel : String) (expectedMode : Mode) (expectedBodySize : Nat) : IO Unit := do
  ensure (DeploymentId.value (Llm.Request.planDeploymentId plan)
      == DeploymentId.value deployment.id)
    s!"{name}: deployment id {DeploymentId.value (Llm.Request.planDeploymentId plan)}, expected {DeploymentId.value deployment.id}"
  ensure (Llm.Request.planRequestedModel plan == expectedModel
      && Llm.Request.planRequestedModel plan == admittedSummary.requestedModel)
    s!"{name}: requested model {Llm.Request.planRequestedModel plan}, expected {expectedModel}"
  ensure (Llm.Request.planUpstreamModel plan == expectedModel
      && Llm.Request.planUpstreamModel plan == admittedSummary.requestedModel)
    s!"{name}: upstream model {Llm.Request.planUpstreamModel plan}, expected {expectedModel}"
  ensure (Llm.Request.planMode plan == expectedMode
      && Llm.Request.planMode plan == admittedSummary.mode)
    s!"{name}: mode {repr (Llm.Request.planMode plan)}, expected {repr expectedMode}"
  ensure (Origin.render (Llm.Request.planOrigin plan) == Origin.render deployment.origin)
    s!"{name}: origin {Origin.render (Llm.Request.planOrigin plan)}, expected {Origin.render deployment.origin}"
  ensure (Llm.Request.planApiVersion plan == deployment.apiVersion)
    s!"{name}: apiVersion {repr (Llm.Request.planApiVersion plan)}, expected {repr deployment.apiVersion}"
  ensure (credentialRefLabel (Llm.Request.planCredentialRef plan)
      == credentialRefLabel deployment.credentialRef)
    s!"{name}: credentialRef {credentialRefLabel (Llm.Request.planCredentialRef plan)}, expected {credentialRefLabel deployment.credentialRef}"
  ensure (Llm.Request.planUsageRole plan == deployment.usageRole
      && Llm.Request.planUsageRole plan == .owner)
    s!"{name}: usageRole {repr (Llm.Request.planUsageRole plan)}, expected {repr deployment.usageRole}"
  ensure (Llm.Request.planBodyBytesCount plan == expectedBodySize
      && Llm.Request.planBodyBytesCount plan == admittedSummary.bodyBytesCount)
    s!"{name}: bodyBytesCount {Llm.Request.planBodyBytesCount plan}, expected {expectedBodySize}"
  let plannedSummary := Llm.Request.planSummary plan
  ensure (plannedSummary.provider == deployment.provider
      && ProviderId.value plannedSummary.provider == "openai"
      && plannedSummary.operation == .responses
      && plannedSummary.requestedModel == admittedSummary.requestedModel
      && plannedSummary.mode == admittedSummary.mode
      && plannedSummary.bodyBytesCount == admittedSummary.bodyBytesCount
      && plannedSummary.nativeHeaderCount == admittedSummary.nativeHeaderCount)
    s!"{name}: plan summary {repr plannedSummary}, expected admitted summary {repr admittedSummary}"

def main : IO Unit := do
  let openai ← expectOk "provider openai" (ProviderId.ofString "openai")
  ensure (ProviderId.value openai == "openai")
    s!"provider control: ofString openai wire name {ProviderId.value openai}"
  ensure (openai == ProviderId.openAI)
    "provider control: ofString openai differs from ProviderId.openAI"

  -- Responses fixture admission control: stream model, stream mode and exact byte count.
  let root ← findRepoRoot (← IO.currentDir) 16
  let fixtureBytes ← readFixtureBytes root "request.json"
  let fixtureText ←
    match String.fromUTF8? fixtureBytes with
    | some text => pure text
    | none => throw <| IO.userError "openai_responses/request.json: fixture is not valid UTF-8"
  ensure (containsSubstr fixtureText "\"model\":\"gpt-syn-responses\"")
    "responses fixture control: missing model gpt-syn-responses"
  ensure (containsSubstr fixtureText "\"stream\":true")
    "responses fixture control: missing stream true"
  let fixtureAdmitted ← admitNamed "openai responses admission" openai .responses fixtureBytes
  let fixtureSummary := Llm.Request.summary fixtureAdmitted
  ensure (fixtureSummary.provider == openai
      && ProviderId.value fixtureSummary.provider == "openai"
      && fixtureSummary.operation == .responses
      && fixtureSummary.requestedModel == "gpt-syn-responses"
      && fixtureSummary.mode == .stream
      && fixtureSummary.bodyBytesCount == fixtureBytes.size
      && fixtureSummary.nativeHeaderCount == 0)
    s!"responses fixture admission: {repr fixtureSummary}"

  let mainIdName := "deploy-syn-responses"
  let mainOrigin := "https://upstream.invalid"
  let mainHost := "upstream.invalid"
  let mainCredRef := "env:SYNTHETIC_RESPONSES_KEY"
  let authorization := "Bearer sk-synthetic-responses-alpha"
  let mainDeployment ← mkDeployment mainIdName openai .responses "gpt-syn-responses"
    none mainOrigin mainCredRef none
  ensure (DeploymentId.value mainDeployment.id == mainIdName
      && mainDeployment.provider == openai
      && mainDeployment.operation == .responses
      && mainDeployment.requestedModel == "gpt-syn-responses")
    "responses deployment control: main deployment fields differ from construction"

  -- Decoy deployments: Chat operation, other provider, DeepSeek Responses, other model.
  let chatDecoy ← mkDeployment "deploy-syn-responses-chat-decoy" openai
    .chatCompletions "gpt-syn-responses" none mainOrigin "env:SYNTHETIC_DECOY_KEY" none
  let providerDecoy ← mkDeployment "deploy-syn-responses-provider-decoy" ProviderId.deepSeek
    .chatCompletions "gpt-syn-responses" none mainOrigin "env:SYNTHETIC_DECOY_KEY" none
  let deepseekResponsesDecoy ← mkDeployment "deploy-syn-responses-deepseek-decoy"
    ProviderId.deepSeek .responses "gpt-syn-responses" none mainOrigin
    "env:SYNTHETIC_DECOY_KEY" none
  let otherModelDecoy ← mkDeployment "deploy-syn-responses-other-model-decoy" openai
    .responses "gpt-syn-responses-other" none mainOrigin "env:SYNTHETIC_DECOY_KEY" none
  ensure (chatDecoy.operation == .chatCompletions
      && providerDecoy.provider == ProviderId.deepSeek
      && deepseekResponsesDecoy.provider == ProviderId.deepSeek
      && deepseekResponsesDecoy.operation == .responses
      && otherModelDecoy.requestedModel == "gpt-syn-responses-other")
    "responses decoy control: decoy deployment keys differ from construction"
  ensure (DeploymentId.value chatDecoy.id != DeploymentId.value mainDeployment.id
      && DeploymentId.value providerDecoy.id != DeploymentId.value mainDeployment.id
      && DeploymentId.value deepseekResponsesDecoy.id != DeploymentId.value mainDeployment.id
      && DeploymentId.value otherModelDecoy.id != DeploymentId.value mainDeployment.id)
    "responses decoy control: decoy id collides with main deployment id"
  let registry ← expectOk "registry" (DeploymentRegistry.ofList [
    chatDecoy, providerDecoy, deepseekResponsesDecoy, otherModelDecoy, mainDeployment])

  -- Planning the fixture stream request selects the Responses deployment amid the decoys.
  let fixturePlan ← expectOk "openai responses fixture plan"
    (Llm.Request.plan registry fixtureAdmitted)
  checkResponsesPlan "openai responses fixture plan" fixturePlan mainDeployment
    fixtureSummary "gpt-syn-responses" .stream fixtureBytes.size
  ensure (Llm.Request.planUpstreamModel fixturePlan == "gpt-syn-responses"
      && Llm.Request.planUpstreamModel fixturePlan == Llm.Request.planRequestedModel fixturePlan)
    "openai responses fixture plan: absent upstream model did not resolve to requested model"

  -- Finite inline request (stream omitted) and explicit stream false both yield .finite.
  let finiteBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic responses finite prompt\"}"
  ensure (!containsSubstr finiteBody "\"stream\"")
    "responses finite body control: omitted-stream body unexpectedly contains stream"
  let finiteAdmitted ← admitNamed "openai responses finite admission" openai .responses
    finiteBody.toUTF8
  let finiteSummary := Llm.Request.summary finiteAdmitted
  ensure (finiteSummary.provider == openai
      && ProviderId.value finiteSummary.provider == "openai"
      && finiteSummary.operation == .responses
      && finiteSummary.requestedModel == "gpt-syn-responses"
      && finiteSummary.mode == .finite
      && finiteSummary.bodyBytesCount == finiteBody.toUTF8.size
      && finiteSummary.nativeHeaderCount == 0)
    s!"responses finite admission: {repr finiteSummary}"
  let finitePlan ← expectOk "openai responses finite plan"
    (Llm.Request.plan registry finiteAdmitted)
  checkResponsesPlan "openai responses finite plan" finitePlan mainDeployment
    finiteSummary "gpt-syn-responses" .finite finiteBody.toUTF8.size

  let falseBody :=
    "{\"model\":\"gpt-syn-responses\",\"stream\":false,\"input\":\"synthetic responses finite false prompt\"}"
  ensure (containsSubstr falseBody "\"stream\":false")
    "responses stream false control: missing stream false"
  let falseAdmitted ← admitNamed "openai responses stream false admission" openai
    .responses falseBody.toUTF8
  let falseSummary := Llm.Request.summary falseAdmitted
  ensure (falseSummary.operation == .responses
      && falseSummary.requestedModel == "gpt-syn-responses"
      && falseSummary.mode == .finite
      && falseSummary.bodyBytesCount == falseBody.toUTF8.size)
    s!"responses stream false admission: {repr falseSummary}"
  let falsePlan ← expectOk "openai responses stream false plan"
    (Llm.Request.plan registry falseAdmitted)
  checkResponsesPlan "openai responses stream false plan" falsePlan mainDeployment
    falseSummary "gpt-syn-responses" .finite falseBody.toUTF8.size

  -- Equal upstream model is accepted; a differing upstream model is refused.
  let equalDeployment ← mkDeployment "deploy-syn-responses-equal" openai .responses
    "gpt-syn-responses" (some "gpt-syn-responses") mainOrigin mainCredRef none
  let equalRegistry ← expectOk "equal registry"
    (DeploymentRegistry.ofList [equalDeployment])
  let equalPlan ← expectOk "openai responses equal upstream plan"
    (Llm.Request.plan equalRegistry finiteAdmitted)
  ensure (DeploymentId.value (Llm.Request.planDeploymentId equalPlan)
      == DeploymentId.value equalDeployment.id)
    "openai responses equal upstream plan: deployment id differs from equal deployment"
  ensure (Llm.Request.planUpstreamModel equalPlan == "gpt-syn-responses"
      && Llm.Request.planUpstreamModel equalPlan == finiteSummary.requestedModel
      && Llm.Request.planUpstreamModel equalPlan == Llm.Request.planRequestedModel equalPlan)
    "openai responses equal upstream plan: upstream model differs from requested model"

  let rewriteDeployment ← mkDeployment "deploy-syn-responses-rewrite" openai .responses
    "gpt-syn-responses" (some "gpt-syn-responses-rewritten") mainOrigin mainCredRef none
  let rewriteRegistry ← expectOk "rewrite registry"
    (DeploymentRegistry.ofList [rewriteDeployment])
  expectRefusal "openai responses model rewrite"
    (Llm.Request.plan rewriteRegistry finiteAdmitted) .modelRewriteUnsupported none

  -- Missing deployment and wrong operation/provider/model decoys are not selected.
  let missingRegistry ← expectOk "missing registry"
    (DeploymentRegistry.ofList [otherModelDecoy])
  expectRefusal "openai responses missing deployment"
    (Llm.Request.plan missingRegistry finiteAdmitted) .deploymentNotFound none
  let decoyCases : List (String × List Deployment) := [
    ("responses plan against chat-operation decoy", [chatDecoy]),
    ("responses plan against wrong-provider decoy", [providerDecoy]),
    ("responses plan against deepseek responses decoy", [deepseekResponsesDecoy]),
    ("responses plan against other-model decoy", [otherModelDecoy]),
    ("responses plan against all decoys",
      [chatDecoy, providerDecoy, deepseekResponsesDecoy, otherModelDecoy])
  ]
  for (name, decoys) in decoyCases do
    let decoyRegistry ← expectOk s!"{name}: registry"
      (DeploymentRegistry.ofList decoys)
    expectRefusal name (Llm.Request.plan decoyRegistry finiteAdmitted) .deploymentNotFound none

  -- DeepSeek Responses and OpenAI Messages remain refused at admission; the OpenAI facade
  -- plan refuses a DeepSeek request on provider.
  let deepseekResponsesRes := admitExcept ProviderId.deepSeek .responses "{}".toUTF8
  expectRefusal "deepseek responses unsupported operation" deepseekResponsesRes
    .unsupportedParameter (some "operation")
  let openaiMessagesRes := admitExcept openai .messages "{}".toUTF8
  expectRefusal "openai messages unsupported operation" openaiMessagesRes
    .unsupportedParameter (some "operation")
  let deepseekBody := "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"
  let deepseekDeployment ← mkDeployment "deploy-syn-deepseek" ProviderId.deepSeek
    .chatCompletions "deepseek-chat" none mainOrigin "env:SYNTHETIC_DEEPSEEK_KEY" none
  let deepseekRegistry ← expectOk "deepseek registry"
    (DeploymentRegistry.ofList [deepseekDeployment])
  let deepseekAdmitted ← admitNamed "deepseek chat admission" ProviderId.deepSeek
    .chatCompletions deepseekBody.toUTF8
  let deepseekSummary := Llm.Request.summary deepseekAdmitted
  ensure (deepseekSummary.provider == ProviderId.deepSeek
      && deepseekSummary.operation == .chatCompletions
      && deepseekSummary.requestedModel == "deepseek-chat"
      && deepseekSummary.mode == .finite
      && deepseekSummary.bodyBytesCount == deepseekBody.toUTF8.size)
    s!"deepseek admission binding control failed: {repr deepseekSummary}"
  expectRefusal "openai facade plan on deepseek request"
    (Llm.OpenAI.plan registry deepseekAdmitted) .unsupportedParameter (some "provider")

  -- Prepared finite Responses request: stream omitted.
  let preparedFinite ← expectOk "openai responses finite prepared"
    (Llm.Request.buildPreparedUpstream finitePlan authorization)
  checkPrepared "openai responses finite prepared" preparedFinite mainOrigin mainHost
    "/v1/responses" authorization finiteBody.toUTF8 .finite

  -- Prepared finite Responses request: explicit stream false.
  let preparedFalse ← expectOk "openai responses stream false prepared"
    (Llm.Request.buildPreparedUpstream falsePlan authorization)
  checkPrepared "openai responses stream false prepared" preparedFalse mainOrigin mainHost
    "/v1/responses" authorization falseBody.toUTF8 .finite

  -- Prepared stream Responses request from the checked-in fixture.
  let preparedFixture ← expectOk "openai responses fixture prepared"
    (Llm.Request.buildPreparedUpstream fixturePlan authorization)
  checkPrepared "openai responses fixture prepared" preparedFixture mainOrigin mainHost
    "/v1/responses" authorization fixtureBytes .stream

  -- Deployment origin with an explicit port drives origin and Host derivation.
  let portOrigin := "https://upstream.invalid:8443"
  let portHost := "upstream.invalid:8443"
  let portModel := "gpt-syn-responses-port"
  let portDeployment ← mkDeployment "deploy-syn-responses-port" openai .responses
    portModel none portOrigin mainCredRef none
  let portRegistry ← expectOk "port registry"
    (DeploymentRegistry.ofList [portDeployment])
  let portBody :=
    "{\"model\":\"gpt-syn-responses-port\",\"input\":\"synthetic responses port prompt\"}"
  let portAdmitted ← admitNamed "openai responses port admission" openai .responses
    portBody.toUTF8
  let portSummary := Llm.Request.summary portAdmitted
  ensure (portSummary.requestedModel == portModel
      && portSummary.mode == .finite
      && portSummary.bodyBytesCount == portBody.toUTF8.size)
    s!"responses port admission: {repr portSummary}"
  let portPlan ← expectOk "openai responses port plan"
    (Llm.Request.plan portRegistry portAdmitted)
  checkResponsesPlan "openai responses port plan" portPlan portDeployment portSummary
    portModel .finite portBody.toUTF8.size
  let preparedPort ← expectOk "openai responses port prepared"
    (Llm.Request.buildPreparedUpstream portPlan authorization)
  checkPrepared "openai responses port prepared" preparedPort portOrigin portHost
    "/v1/responses" authorization portBody.toUTF8 .finite

  -- Inert extension, trailing whitespace and multi-byte UTF-8 stay in the sealed body; raw
  -- marker tokens never reach the origin, path, headers or query.
  let markerOrigin := "https://evil.invalid"
  let markerPath := "/evil/v1?x=1"
  let markerHeader := "Host: injected"
  let inertMarker := "synthetic-responses-inert-marker"
  let unicodeMarker := "héllo ✓ 😀"
  let markerBody :=
    "{\"model\":\"gpt-syn-responses\",\"input\":\"synthetic responses marker "
      ++ markerOrigin ++ " " ++ markerPath ++ " " ++ markerHeader ++ " " ++ unicodeMarker
      ++ "\",\"synthetic_extension\":{\"note\":\"" ++ inertMarker ++ "\"}} \t\r\n"
  ensure (containsSubstr markerBody markerOrigin
      && containsSubstr markerBody markerPath
      && containsSubstr markerBody markerHeader
      && containsSubstr markerBody inertMarker
      && containsSubstr markerBody unicodeMarker
      && markerBody.endsWith " \t\r\n")
    "responses marker body control: raw body lacks expected synthetic markers or trailing bytes"
  let markerAdmitted ← admitNamed "openai responses marker admission" openai .responses
    markerBody.toUTF8
  let markerSummary := Llm.Request.summary markerAdmitted
  ensure (markerSummary.operation == .responses
      && markerSummary.requestedModel == "gpt-syn-responses"
      && markerSummary.mode == .finite
      && markerSummary.bodyBytesCount == markerBody.toUTF8.size)
    s!"responses marker admission: {repr markerSummary}"
  let markerPlan ← expectOk "openai responses marker plan"
    (Llm.Request.plan registry markerAdmitted)
  checkResponsesPlan "openai responses marker plan" markerPlan mainDeployment markerSummary
    "gpt-syn-responses" .finite markerBody.toUTF8.size
  let preparedMarker ← expectOk "openai responses marker prepared"
    (Llm.Request.buildPreparedUpstream markerPlan authorization)
  checkPrepared "openai responses marker prepared" preparedMarker mainOrigin mainHost
    "/v1/responses" authorization markerBody.toUTF8 .finite
  let markerHeaders := Llm.Request.headers preparedMarker
  for (name, value) in markerHeaders do
    ensure (!containsSubstr name "evil" && !containsSubstr value "evil"
        && !containsSubstr name "injected" && !containsSubstr value "injected"
        && !containsSubstr name inertMarker && !containsSubstr value inertMarker)
      s!"responses marker body: leaked synthetic marker into header {repr (name, value)}"
  ensure (!containsSubstr (Llm.Request.origin preparedMarker) "evil"
      && !containsSubstr (Llm.Request.origin preparedMarker) inertMarker
      && !containsSubstr (Llm.Request.path preparedMarker) "evil"
      && !containsSubstr (Llm.Request.path preparedMarker) inertMarker)
    "responses marker body: leaked synthetic marker into origin or path"
  ensure (Llm.Request.query preparedMarker == none)
    "responses marker body: produced a query"
  match String.fromUTF8? (Llm.Request.bodyBytes preparedMarker) with
  | some text =>
      ensure (containsSubstr text markerOrigin
          && containsSubstr text markerPath
          && containsSubstr text markerHeader
          && containsSubstr text inertMarker
          && containsSubstr text unicodeMarker)
        "responses marker body: prepared body bytes lost the synthetic markers"
  | none =>
      throw <| IO.userError "responses marker body: prepared body bytes are not UTF-8"

  -- OpenAI facade admission, planning, credential and prepared upstream for Responses.
  let facadeAdmitted ← expectOk "openai facade responses admission"
    (Llm.OpenAI.admit RequestLimits.default {
      provider := ProviderId.openAI
      operation := .responses
      body := finiteBody.toUTF8
      nativeHeaders := []
    })
  let facadeSummary := Llm.Request.summary facadeAdmitted
  ensure (facadeSummary.provider == ProviderId.openAI
      && ProviderId.value facadeSummary.provider == "openai"
      && facadeSummary.operation == .responses
      && facadeSummary.requestedModel == "gpt-syn-responses"
      && facadeSummary.mode == .finite
      && facadeSummary.bodyBytesCount == finiteBody.toUTF8.size)
    s!"openai facade responses admission: {repr facadeSummary}"
  let facadePlan ← expectOk "openai facade responses plan"
    (Llm.OpenAI.plan registry facadeAdmitted)
  checkResponsesPlan "openai facade responses plan" facadePlan mainDeployment facadeSummary
    "gpt-syn-responses" .finite finiteBody.toUTF8.size
  let credential ← expectOk "openai facade credential"
    (Llm.OpenAI.Credential.ofSecret "sk-synthetic-responses-alpha")
  ensure (Llm.OpenAI.Credential.authorizationHeaderValue credential == authorization)
    s!"openai facade credential: authorization header differs from expected bearer"
  let facadePrepared ← expectOk "openai facade responses prepared"
    (Llm.OpenAI.buildUpstreamRequest facadePlan credential)
  checkPrepared "openai facade responses prepared" facadePrepared mainOrigin mainHost
    "/v1/responses" authorization finiteBody.toUTF8 .finite

  -- Invalid authorization values still refuse; an oversized valid bearer hits the header bound.
  expectRefusal "responses prepared non-bearer scheme"
    (Llm.Request.buildPreparedUpstream finitePlan "Basic sk-synthetic-responses-alpha")
    .invalidCredential none
  expectRefusal "responses prepared empty secret"
    (Llm.Request.buildPreparedUpstream finitePlan "Bearer ")
    .invalidCredential none
  expectRefusal "responses prepared space in secret"
    (Llm.Request.buildPreparedUpstream finitePlan "Bearer has space")
    .invalidCredential none
  expectRefusal "responses prepared CR in secret"
    (Llm.Request.buildPreparedUpstream finitePlan "Bearer sk-synthetic\r-responses")
    .invalidCredential none
  let oversizedSecret := String.ofList (List.replicate 8193 'a')
  let oversized := "Bearer " ++ oversizedSecret
  ensure (oversized.length == 7 + 8193
      && oversized == "Bearer " ++ oversizedSecret
      && oversizedSecret.length == 8193
      && oversizedSecret.toList.all (fun c => c == 'a'))
    s!"oversized authorization control: length {oversized.length}"
  expectRefusal "responses prepared oversized authorization"
    (Llm.Request.buildPreparedUpstream finitePlan oversized)
    .invalidHeaderValue (some "Authorization")

  -- DeepSeek prepared request through the shared builder stays at /chat/completions.
  let deepseekPlan ← expectOk "deepseek plan"
    (Llm.Request.plan deepseekRegistry deepseekAdmitted)
  let deepseekAuthorization := "Bearer sk-synthetic-deepseek-alpha"
  let preparedDeepseek ← expectOk "deepseek prepared"
    (Llm.Request.buildPreparedUpstream deepseekPlan deepseekAuthorization)
  checkPrepared "deepseek prepared" preparedDeepseek mainOrigin mainHost
    "/chat/completions" deepseekAuthorization deepseekBody.toUTF8 .finite

  -- OpenAI Chat Completions prepared request stays at /v1/chat/completions.
  let chatBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai chat prepared prompt\"}]}"
  let chatDeployment ← mkDeployment "deploy-syn-chat" openai .chatCompletions
    "gpt-syn-chat" none mainOrigin mainCredRef none
  let chatRegistry ← expectOk "chat registry"
    (DeploymentRegistry.ofList [chatDeployment])
  let chatAdmitted ← admitNamed "openai chat admission" openai .chatCompletions
    chatBody.toUTF8
  let chatSummary := Llm.Request.summary chatAdmitted
  ensure (chatSummary.provider == openai
      && chatSummary.operation == .chatCompletions
      && chatSummary.requestedModel == "gpt-syn-chat"
      && chatSummary.mode == .finite
      && chatSummary.bodyBytesCount == chatBody.toUTF8.size
      && chatSummary.nativeHeaderCount == 0)
    s!"openai chat admission binding control failed: {repr chatSummary}"
  let chatPlan ← expectOk "openai chat plan"
    (Llm.Request.plan chatRegistry chatAdmitted)
  let chatAuthorization := "Bearer sk-synthetic-chat-alpha"
  let preparedChat ← expectOk "openai chat prepared"
    (Llm.Request.buildPreparedUpstream chatPlan chatAuthorization)
  checkPrepared "openai chat prepared" preparedChat mainOrigin mainHost
    "/v1/chat/completions" chatAuthorization chatBody.toUTF8 .finite

  IO.println "C18b: PASS"
