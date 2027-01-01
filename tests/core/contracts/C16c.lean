import Llm

open Llm.Error
open Llm.Limits
open Llm.Deployment

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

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

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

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

def admitBody (provider : ProviderId) (body : String) :
    IO Llm.Request.ValidatedRequest := do
  expectOk "admission" (Llm.Request.admit RequestLimits.default {
    provider := provider
    operation := .chatCompletions
    body := body.toUTF8
    nativeHeaders := []
  })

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

def main : IO Unit := do
  let openai ← expectOk "provider openai" (ProviderId.ofString "openai")
  ensure (ProviderId.value openai == "openai")
    s!"provider control: ofString openai wire name {ProviderId.value openai}"

  let finiteBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai prepared prompt\"}]}"
  let streamBody :=
    "{\"model\":\"gpt-syn-chat\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai prepared stream prompt\"}]}"
  let mainIdName := "deploy-syn-openai"
  let mainOrigin := "https://upstream.invalid"
  let mainHost := "upstream.invalid"
  let mainCredRef := "env:SYNTHETIC_OPENAI_KEY"
  let authorization := "Bearer sk-synthetic-openai-alpha"
  let deployment ← mkDeployment mainIdName openai .chatCompletions "gpt-syn-chat"
    none mainOrigin mainCredRef none
  let registry ← expectOk "registry" (DeploymentRegistry.ofList [deployment])

  -- Finite OpenAI prepared request.
  let finiteAdmitted ← admitBody openai finiteBody
  let finiteSummary := Llm.Request.summary finiteAdmitted
  ensure (finiteSummary.provider == openai
      && ProviderId.value finiteSummary.provider == "openai"
      && finiteSummary.requestedModel == "gpt-syn-chat"
      && finiteSummary.mode == .finite
      && finiteSummary.bodyBytesCount == finiteBody.toUTF8.size)
    s!"finite admission binding control failed: {repr finiteSummary}"
  let finitePlan ← expectOk "openai finite plan" (Llm.Request.plan registry finiteAdmitted)
  ensure (Llm.Request.planMode finitePlan == .finite
      && Llm.Request.planMode finitePlan == finiteSummary.mode)
    s!"openai finite plan: mode {repr (Llm.Request.planMode finitePlan)}, expected {repr finiteSummary.mode}"
  let preparedFinite ← expectOk "openai finite prepared"
    (Llm.Request.buildPreparedUpstream finitePlan authorization)
  checkPrepared "openai finite prepared" preparedFinite mainOrigin mainHost
    "/v1/chat/completions" authorization finiteBody.toUTF8 .finite

  -- Stream OpenAI prepared request derives Accept from the planned mode.
  let streamAdmitted ← admitBody openai streamBody
  let streamSummary := Llm.Request.summary streamAdmitted
  ensure (streamSummary.mode == .stream
      && streamSummary.bodyBytesCount == streamBody.toUTF8.size)
    s!"stream admission binding control failed: {repr streamSummary}"
  let streamPlan ← expectOk "openai stream plan" (Llm.Request.plan registry streamAdmitted)
  ensure (Llm.Request.planMode streamPlan == .stream
      && Llm.Request.planMode streamPlan == streamSummary.mode)
    s!"openai stream plan: mode {repr (Llm.Request.planMode streamPlan)}, expected {repr streamSummary.mode}"
  let preparedStream ← expectOk "openai stream prepared"
    (Llm.Request.buildPreparedUpstream streamPlan authorization)
  checkPrepared "openai stream prepared" preparedStream mainOrigin mainHost
    "/v1/chat/completions" authorization streamBody.toUTF8 .stream

  -- Host and origin are derived from the selected deployment's canonical origin.
  let portIdName := "deploy-syn-openai-port"
  let portModel := "gpt-syn-chat-port"
  let portOrigin := "https://upstream.invalid:8443"
  let portHost := "upstream.invalid:8443"
  let portDeployment ← mkDeployment portIdName openai .chatCompletions portModel
    none portOrigin mainCredRef none
  let portRegistry ← expectOk "port registry"
    (DeploymentRegistry.ofList [portDeployment])
  let portBody :=
    "{\"model\":\"gpt-syn-chat-port\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai port prompt\"}]}"
  let portAdmitted ← admitBody openai portBody
  let portPlan ← expectOk "openai port plan" (Llm.Request.plan portRegistry portAdmitted)
  let preparedPort ← expectOk "openai port prepared"
    (Llm.Request.buildPreparedUpstream portPlan authorization)
  checkPrepared "openai port prepared" preparedPort portOrigin portHost
    "/v1/chat/completions" authorization portBody.toUTF8 .finite

  -- Invalid authorization values refuse with invalidCredential / invalidHeaderValue.
  expectRefusal "openai prepared non-bearer scheme"
    (Llm.Request.buildPreparedUpstream finitePlan "Basic sk-synthetic-openai-alpha")
    .invalidCredential none
  expectRefusal "openai prepared empty secret"
    (Llm.Request.buildPreparedUpstream finitePlan "Bearer ")
    .invalidCredential none
  expectRefusal "openai prepared space in secret"
    (Llm.Request.buildPreparedUpstream finitePlan "Bearer has space")
    .invalidCredential none
  expectRefusal "openai prepared CR in secret"
    (Llm.Request.buildPreparedUpstream finitePlan "Bearer sk-synthetic\r-openai")
    .invalidCredential none
  let oversized := "Bearer " ++ String.ofList (List.replicate 8193 'a')
  ensure (oversized.length == 7 + 8193)
    s!"oversized authorization control: length {oversized.length}"
  expectRefusal "openai prepared oversized authorization"
    (Llm.Request.buildPreparedUpstream finitePlan oversized)
    .invalidHeaderValue (some "Authorization")

  -- DeepSeek prepared request through the same builder keeps its own path and headers.
  let deepseekBody := "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"
  let deepseekDeployment ← mkDeployment "deploy-syn-deepseek" ProviderId.deepSeek
    .chatCompletions "deepseek-chat" none mainOrigin "env:SYNTHETIC_DEEPSEEK_KEY" none
  let deepseekRegistry ← expectOk "deepseek registry"
    (DeploymentRegistry.ofList [deepseekDeployment])
  let deepseekAdmitted ← admitBody ProviderId.deepSeek deepseekBody
  let deepseekSummary := Llm.Request.summary deepseekAdmitted
  ensure (deepseekSummary.provider == ProviderId.deepSeek
      && deepseekSummary.mode == .finite
      && deepseekSummary.bodyBytesCount == deepseekBody.toUTF8.size)
    s!"deepseek admission binding control failed: {repr deepseekSummary}"
  let deepseekPlan ← expectOk "deepseek plan"
    (Llm.Request.plan deepseekRegistry deepseekAdmitted)
  let deepseekAuthorization := "Bearer sk-synthetic-deepseek-alpha"
  let preparedDeepseek ← expectOk "deepseek prepared"
    (Llm.Request.buildPreparedUpstream deepseekPlan deepseekAuthorization)
  checkPrepared "deepseek prepared" preparedDeepseek mainOrigin mainHost
    "/chat/completions" deepseekAuthorization deepseekBody.toUTF8 .finite

  -- Body tokens cannot alter origin, path, query or headers; they stay in the body bytes.
  let markerOrigin := "https://evil.invalid"
  let markerPath := "/evil/v1?x=1"
  let markerHeader := "Host: injected"
  let markerBody :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic marker "
      ++ markerOrigin ++ " " ++ markerPath ++ " " ++ markerHeader ++ "\"}]}"
  ensure (containsSubstr markerBody markerOrigin
      && containsSubstr markerBody markerPath
      && containsSubstr markerBody markerHeader)
    "marker body control: raw body lacks the synthetic marker tokens"
  let markerAdmitted ← admitBody openai markerBody
  let markerPlan ← expectOk "openai marker plan" (Llm.Request.plan registry markerAdmitted)
  let preparedMarker ← expectOk "openai marker prepared"
    (Llm.Request.buildPreparedUpstream markerPlan authorization)
  checkPrepared "openai marker prepared" preparedMarker mainOrigin mainHost
    "/v1/chat/completions" authorization markerBody.toUTF8 .finite
  let markerHeaders := Llm.Request.headers preparedMarker
  for (name, value) in markerHeaders do
    ensure (!containsSubstr name "evil" && !containsSubstr value "evil"
        && !containsSubstr name "injected" && !containsSubstr value "injected")
      s!"marker body leaked into header {repr (name, value)}"
  ensure (!containsSubstr (Llm.Request.origin preparedMarker) "evil"
      && !containsSubstr (Llm.Request.path preparedMarker) "evil")
    "marker body leaked into origin or path"
  ensure (Llm.Request.query preparedMarker == none)
    "marker body produced a query"
  match String.fromUTF8? (Llm.Request.bodyBytes preparedMarker) with
  | some text =>
      ensure (containsSubstr text markerOrigin
          && containsSubstr text markerPath
          && containsSubstr text markerHeader)
        "marker body: prepared body bytes lost the synthetic tokens"
  | none =>
      throw <| IO.userError "marker body: prepared body bytes are not UTF-8"

  IO.println "C16c: PASS"
