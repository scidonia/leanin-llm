import Llm

open Llm.Error
open Llm.Limits
open Llm.Deployment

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

def mkDeployment (idName : String) (provider : ProviderId) (operation : Operation)
    (requestedModel : String) (originName : String) (credentialRefName : String) :
    IO Deployment := do
  let id ← expectOk s!"deployment id {idName}" (DeploymentId.ofString idName)
  let origin ← expectOk s!"origin {originName}" (Origin.ofString originName)
  let credentialRef ← expectOk s!"credential ref {credentialRefName}"
    (CredentialRef.ofString credentialRefName)
  pure {
    id := id
    provider := provider
    operation := operation
    requestedModel := requestedModel
    upstreamModel := none
    origin := origin
    apiVersion := none
    credentialRef := credentialRef
    usageRole := .owner
  }

def expectedHeaders (host authorization : String) (bodySize : Nat) (mode : Mode) :
    List (String × String) :=
  let accept :=
    match mode with
    | .finite => "application/json"
    | .stream => "text/event-stream"
  [
    ("Host", host),
    ("Authorization", authorization),
    ("Content-Type", "application/json"),
    ("Content-Length", toString bodySize),
    ("Accept", accept)
  ]

def checkPrepared (name : String) (prepared : Llm.Request.UpstreamRequest)
    (origin host path authorization : String) (bodyBytes : ByteArray)
    (mode : Mode) : IO Unit := do
  ensure (Llm.Request.method prepared == "POST")
    s!"{name}: method {repr (Llm.Request.method prepared)}, expected POST"
  ensure (Llm.Request.origin prepared == origin)
    s!"{name}: origin {repr (Llm.Request.origin prepared)}, expected {repr origin}"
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

partial def findRepoRoot (start : System.FilePath) (fuel : Nat) : IO System.FilePath := do
  if (← System.FilePath.isDir (start / "tests" / "fixtures" / "providers"))
      && (← System.FilePath.isDir (start / "packages" / "client-leanin")) then
    pure start
  else
    match start.parent with
    | some parent =>
        if fuel == 0 then
          throw <| IO.userError s!"could not locate repository root from {start.toString}"
        else findRepoRoot parent (fuel - 1)
    | none =>
        throw <| IO.userError s!"could not locate repository root from {start.toString}"

partial def listLeanFiles (dir : System.FilePath) (pre : String) : IO (List String) := do
  let entries ← System.FilePath.readDir dir
  let names := entries.toList.map (fun entry => entry.fileName)
  let rec go (remaining : List String) (acc : List String) : IO (List String) := do
    match remaining with
    | [] => pure acc
    | name :: rest =>
        let rel := if pre.isEmpty then name else pre ++ "/" ++ name
        let full := dir / name
        if ← System.FilePath.isDir full then
          let nested ← listLeanFiles full rel
          go rest (acc ++ nested)
        else if name.endsWith ".lean" then
          go rest (rel :: acc)
        else
          go rest acc
  go names []

def lowercaseAscii (s : String) : String :=
  String.ofList (s.toList.map (fun c =>
    let n := c.toNat
    if 65 ≤ n && n ≤ 90 then Char.ofNat (n + 32) else c))

def guardedProviderTokens : List String := [
  "anthropic",
  "azure"
]

def containsGuardedProviderToken (text : String) : Bool :=
  let lower := lowercaseAscii text
  guardedProviderTokens.any fun token => (lower.splitOn token).length > 1

def scanGatewayLibrarySources (root : System.FilePath) : IO (List String) := do
  let gatewayDir := root / "packages" / "gateway-leanin"
  let nested ← listLeanFiles (gatewayDir / "LlmGatewayLeanin") "LlmGatewayLeanin"
  let files := "LlmGatewayLeanin.lean" :: nested
  let rec scanFiles (remaining : List String) (acc : List String) : IO (List String) := do
    match remaining with
    | [] => pure acc
    | rel :: rest =>
        let source ← IO.FS.readFile (gatewayDir / rel)
        let mut hits := acc
        let mut lineNo := 0
        for line in source.splitOn "\n" do
          lineNo := lineNo + 1
          if containsGuardedProviderToken line then
            hits := hits ++ ["gateway-leanin/" ++ rel ++ ":" ++ toString lineNo ++ ":" ++ line]
        scanFiles rest hits
  scanFiles files []

def main : IO Unit := do
  let root ← findRepoRoot (← IO.currentDir) 16

  -- 1. OpenAI Chat Completions end to end through the OpenAI facade.
  let openaiModel := "gpt-syn-chat"
  let openaiBody :=
    "{\"model\":\"" ++ openaiModel ++
    "\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai chat check prompt\"}]}"
  let openaiProvider ← expectOk "provider openai" (ProviderId.ofString "openai")
  ensure (ProviderId.value openaiProvider == "openai" && openaiProvider == ProviderId.openAI)
    s!"openai provider control: wire name {ProviderId.value openaiProvider}"
  let openaiAdmitted ← expectOk "openai admit"
    (Llm.OpenAI.admit RequestLimits.default {
      provider := openaiProvider
      operation := .chatCompletions
      body := openaiBody.toUTF8
      nativeHeaders := []
    })
  let openaiSummary := Llm.Request.summary openaiAdmitted
  ensure (openaiSummary.provider == openaiProvider
      && openaiSummary.operation == .chatCompletions
      && openaiSummary.requestedModel == openaiModel
      && openaiSummary.mode == .finite
      && openaiSummary.bodyBytesCount == openaiBody.toUTF8.size
      && openaiSummary.nativeHeaderCount == 0)
    s!"openai admit summary {repr openaiSummary}"

  let openaiOrigin := "https://upstream.invalid"
  let openaiHost := "upstream.invalid"
  let openaiDeployment ← mkDeployment "deploy-syn-openai" openaiProvider .chatCompletions
    openaiModel openaiOrigin "env:SYNTHETIC_OPENAI_KEY"
  let openaiRegistry ← expectOk "openai registry"
    (DeploymentRegistry.ofList [openaiDeployment])
  let openaiPlan ← expectOk "openai plan" (Llm.OpenAI.plan openaiRegistry openaiAdmitted)
  ensure (DeploymentId.value (Llm.OpenAI.deploymentId openaiPlan) == "deploy-syn-openai")
    s!"openai plan: deployment id {DeploymentId.value (Llm.OpenAI.deploymentId openaiPlan)}"
  ensure (Llm.OpenAI.requestedModel openaiPlan == openaiModel
      && Llm.OpenAI.upstreamModel openaiPlan == openaiModel)
    s!"openai plan: models {Llm.OpenAI.requestedModel openaiPlan}/{Llm.OpenAI.upstreamModel openaiPlan}"
  ensure (Llm.OpenAI.mode openaiPlan == .finite
      && Origin.render (Llm.OpenAI.origin openaiPlan) == openaiOrigin
      && credentialRefLabel (Llm.OpenAI.credentialRef openaiPlan) == "env:SYNTHETIC_OPENAI_KEY"
      && Llm.OpenAI.usageRole openaiPlan == .owner
      && Llm.OpenAI.bodyBytesCount openaiPlan == openaiBody.toUTF8.size)
    "openai plan accessors differ from the selected deployment"

  let openaiSecret := "sk-synthetic-openai-secret"
  let openaiCredential ← expectOk "openai credential"
    (Llm.OpenAI.Credential.ofSecret openaiSecret)
  ensure (Llm.OpenAI.Credential.authorizationHeaderValue openaiCredential
      == "Bearer " ++ openaiSecret)
    "openai credential: authorization header value mismatch"
  expectRefusal "openai empty credential"
    (Llm.OpenAI.Credential.ofSecret "") .invalidCredential none
  expectRefusal "openai credential with space"
    (Llm.OpenAI.Credential.ofSecret "sk-synthetic has-space") .invalidCredential none

  let openaiPrepared ← expectOk "openai prepared"
    (Llm.OpenAI.buildUpstreamRequest openaiPlan openaiCredential)
  checkPrepared "openai prepared" openaiPrepared openaiOrigin openaiHost
    "/v1/chat/completions" ("Bearer " ++ openaiSecret) openaiBody.toUTF8 .finite

  -- 2. OpenAI finite classification through the facade.
  let openaiResponse :=
    "{\"id\":\"chatcmpl-syn-check\",\"model\":\"" ++ openaiModel ++
    "\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"synthetic\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":3,\"total_tokens\":8}}"
  let openaiResult := Llm.OpenAI.classifyFinite 200 openaiResponse.toUTF8
  ensure (openaiResult.outcome == .success)
    s!"openai classifyFinite: outcome {repr openaiResult.outcome}, expected success"
  ensure (openaiResult.snapshot.observedModel == some openaiModel
      && openaiResult.snapshot.finishReason == some "stop"
      && openaiResult.snapshot.usage.availability == .complete
      && openaiResult.snapshot.usage.input == .known 5
      && openaiResult.snapshot.usage.output == .known 3
      && openaiResult.snapshot.usage.totalReported == .known 8
      && openaiResult.snapshot.done
      && openaiResult.snapshot.jsonEventCount == 1
      && openaiResult.snapshot.observedBytes == openaiResponse.toUTF8.size
      && !openaiResult.snapshot.sawErrorEvent)
    s!"openai classifyFinite snapshot {repr openaiResult.snapshot}"
  let openaiErrorBody :=
    "{\"error\":{\"message\":\"synthetic openai error\",\"type\":\"synthetic_error_type\",\"code\":\"synthetic_error_code\"}}"
  let openaiErrorResult := Llm.OpenAI.classifyFinite 200 openaiErrorBody.toUTF8
  ensure (openaiErrorResult.outcome == .providerError none (some "synthetic_error_code"))
    s!"openai classifyFinite error: outcome {repr openaiErrorResult.outcome}"
  ensure (openaiErrorResult.snapshot.sawErrorEvent
      && openaiErrorResult.snapshot.errorEventCode == some "synthetic_error_code")
    "openai classifyFinite error snapshot fields mismatch"
  let openaiStatusResult := Llm.OpenAI.classifyFinite 503 openaiErrorBody.toUTF8
  ensure (openaiStatusResult.outcome == .providerError (some 503) none
      && openaiStatusResult.snapshot.observedBytes == openaiErrorBody.toUTF8.size
      && openaiStatusResult.snapshot.errorEventCode == none
      && !openaiStatusResult.snapshot.sawErrorEvent)
    s!"openai classifyFinite non-200 result {repr openaiStatusResult}"

  -- 3. DeepSeek admission, planning, prepared request and finite classification stay intact.
  let deepseekModel := "deepseek-chat"
  let deepseekBody :=
    "{\"model\":\"" ++ deepseekModel ++
    "\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic deepseek chat check prompt\"}]}"
  let deepseekAdmitted ← expectOk "deepseek admit"
    (Llm.DeepSeek.admit RequestLimits.default {
      provider := ProviderId.deepSeek
      operation := .chatCompletions
      body := deepseekBody.toUTF8
      nativeHeaders := []
    })
  let deepseekSummary := Llm.Request.summary deepseekAdmitted
  ensure (deepseekSummary.provider == ProviderId.deepSeek
      && deepseekSummary.operation == .chatCompletions
      && deepseekSummary.requestedModel == deepseekModel
      && deepseekSummary.mode == .finite
      && deepseekSummary.bodyBytesCount == deepseekBody.toUTF8.size
      && deepseekSummary.nativeHeaderCount == 0)
    s!"deepseek admit summary {repr deepseekSummary}"
  let deepseekOrigin := "https://upstream.invalid"
  let deepseekHost := "upstream.invalid"
  let deepseekDeployment ← mkDeployment "deploy-syn-deepseek" ProviderId.deepSeek
    .chatCompletions deepseekModel deepseekOrigin "env:SYNTHETIC_DEEPSEEK_KEY"
  let deepseekRegistry ← expectOk "deepseek registry"
    (DeploymentRegistry.ofList [deepseekDeployment])
  let deepseekPlan ← expectOk "deepseek plan"
    (Llm.DeepSeek.plan deepseekRegistry deepseekAdmitted)
  ensure (DeploymentId.value (Llm.DeepSeek.deploymentId deepseekPlan) == "deploy-syn-deepseek"
      && Llm.DeepSeek.requestedModel deepseekPlan == deepseekModel
      && Llm.DeepSeek.upstreamModel deepseekPlan == deepseekModel
      && Llm.DeepSeek.mode deepseekPlan == .finite
      && Origin.render (Llm.DeepSeek.origin deepseekPlan) == deepseekOrigin
      && Llm.DeepSeek.bodyBytesCount deepseekPlan == deepseekBody.toUTF8.size)
    "deepseek plan accessors changed"
  let deepseekSecret := "sk-synthetic-deepseek-secret"
  let deepseekCredential ← expectOk "deepseek credential"
    (Llm.DeepSeek.Credential.ofSecret deepseekSecret)
  let deepseekPrepared ← expectOk "deepseek prepared"
    (Llm.DeepSeek.buildUpstreamRequest deepseekPlan deepseekCredential)
  checkPrepared "deepseek prepared" deepseekPrepared deepseekOrigin deepseekHost
    "/chat/completions" ("Bearer " ++ deepseekSecret) deepseekBody.toUTF8 .finite

  let deepseekResponse :=
    "{\"id\":\"chatcmpl-syn-ds-check\",\"model\":\"" ++ deepseekModel ++
    "\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"synthetic\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":4,\"total_tokens\":13}}"
  let deepseekResult := Llm.DeepSeek.classifyFinite 200 deepseekResponse.toUTF8
  ensure (deepseekResult.outcome == .success)
    s!"deepseek classifyFinite: outcome {repr deepseekResult.outcome}, expected success"
  ensure (deepseekResult.snapshot.observedModel == some deepseekModel
      && deepseekResult.snapshot.finishReason == some "stop"
      && deepseekResult.snapshot.usage.availability == .complete
      && deepseekResult.snapshot.usage.input == .known 9
      && deepseekResult.snapshot.usage.output == .known 4
      && deepseekResult.snapshot.usage.totalReported == .known 13
      && deepseekResult.snapshot.done
      && deepseekResult.snapshot.jsonEventCount == 1
      && deepseekResult.snapshot.observedBytes == deepseekResponse.toUTF8.size
      && !deepseekResult.snapshot.sawErrorEvent)
    s!"deepseek classifyFinite snapshot changed: {repr deepseekResult.snapshot}"
  let deepseekStatusResult := Llm.DeepSeek.classifyFinite 503 deepseekResponse.toUTF8
  ensure (deepseekStatusResult.outcome == .providerError (some 503) none
      && deepseekStatusResult.snapshot.observedBytes == deepseekResponse.toUTF8.size
      && !deepseekStatusResult.snapshot.done
      && deepseekStatusResult.snapshot.usage == Llm.Usage.UsageReport.empty)
    s!"deepseek classifyFinite non-200 changed: {repr deepseekStatusResult}"

  -- 4. Cross-provider facade refusals.
  expectRefusal "deepseek plan refuses openai request"
    (Llm.DeepSeek.plan openaiRegistry openaiAdmitted)
    .unsupportedParameter (some "provider")
  expectRefusal "deepseek buildUpstreamRequest refuses openai plan"
    (Llm.DeepSeek.buildUpstreamRequest openaiPlan deepseekCredential)
    .unsupportedParameter (some "provider")
  expectRefusal "openai plan refuses deepseek request"
    (Llm.OpenAI.plan deepseekRegistry deepseekAdmitted)
    .unsupportedParameter (some "provider")
  expectRefusal "openai buildUpstreamRequest refuses deepseek plan"
    (Llm.OpenAI.buildUpstreamRequest deepseekPlan openaiCredential)
    .unsupportedParameter (some "provider")

  -- 5. The gateway library sources guard the still-unimplemented Anthropic and Azure provider
  -- tokens in `LlmGatewayLeanin.lean` and `LlmGatewayLeanin/**/*.lean` (excluding `check/` and
  -- `lakefile.lean`).
  ensure (containsGuardedProviderToken "Anthropic route")
    "package route detector control: did not match anthropic"
  ensure (containsGuardedProviderToken "Azure route")
    "package route detector control: did not match azure"
  ensure (guardedProviderTokens == ["anthropic", "azure"])
    "package route detector token list: expected only anthropic and azure"
  ensure (guardedProviderTokens.all fun token =>
      containsGuardedProviderToken s!"synthetic prefix {token} suffix")
    "package route detector positive controls: every guarded token must match"
  ensure (!containsGuardedProviderToken "POST /openai/v1/responses")
    "package route detector negative control: OpenAI Responses ingress path must pass"
  ensure (!containsGuardedProviderToken "POST /v1/responses")
    "package route detector negative control: bare responses target must pass"
  ensure (!containsGuardedProviderToken "Provider OpenAi_Responses Route")
    "package route detector negative control: openai_responses must pass"
  ensure (!containsGuardedProviderToken "provider-openai-responses-route")
    "package route detector negative control: openai-responses must pass"
  ensure (!containsGuardedProviderToken "OpenAiResponses route")
    "package route detector negative control: openairesponses must pass"
  ensure (!containsGuardedProviderToken "POST /openai/v1/chat/completions")
    "package route detector negative control: OpenAI Chat ingress path must pass"
  ensure (!containsGuardedProviderToken "POST /deepseek/v1/chat/completions")
    "package route detector negative control: DeepSeek ingress path must pass"
  ensure (!containsGuardedProviderToken "Llm.OpenAI.plan")
    "package route detector negative control: Llm.OpenAI must pass"
  ensure (!containsGuardedProviderToken "gpt-syn-chat")
    "package route detector negative control: synthetic OpenAI model must pass"
  let hits ← scanGatewayLibrarySources root
  ensure (hits.isEmpty)
    s!"gateway library sources contain a still-unimplemented provider token: {repr hits}"

  IO.println "openai_chat_check: PASS"
