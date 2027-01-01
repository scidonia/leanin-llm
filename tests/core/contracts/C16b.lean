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

def main : IO Unit := do
  let openai ← expectOk "provider openai" (ProviderId.ofString "openai")
  ensure (ProviderId.value openai == "openai")
    s!"provider control: ofString openai wire name {ProviderId.value openai}"

  -- Main OpenAI body and deployment: absent upstreamModel resolves to the requested model.
  let body :=
    "{\"model\":\"gpt-syn-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai plan prompt\"}]}"
  let admitted ← admitBody openai body
  let admittedSummary := Llm.Request.summary admitted
  ensure (admittedSummary.provider == openai
      && ProviderId.value admittedSummary.provider == "openai"
      && admittedSummary.operation == .chatCompletions
      && admittedSummary.requestedModel == "gpt-syn-chat"
      && admittedSummary.mode == .finite
      && admittedSummary.bodyBytesCount == body.toUTF8.size)
    s!"admission binding control failed: {repr admittedSummary}"

  let mainIdName := "deploy-syn-openai"
  let mainOrigin := "https://upstream.invalid"
  let mainCredRef := "env:SYNTHETIC_OPENAI_KEY"
  let deployment ← mkDeployment mainIdName openai .chatCompletions "gpt-syn-chat"
    none mainOrigin mainCredRef none
  let registry ← expectOk "registry" (DeploymentRegistry.ofList [deployment])

  let plan ← expectOk "openai plan" (Llm.Request.plan registry admitted)
  ensure (DeploymentId.value (Llm.Request.planDeploymentId plan)
      == DeploymentId.value deployment.id)
    s!"openai plan: deployment id {DeploymentId.value (Llm.Request.planDeploymentId plan)}, expected {DeploymentId.value deployment.id}"
  ensure (DeploymentId.value deployment.id == mainIdName)
    s!"deployment control: id {DeploymentId.value deployment.id}, expected {mainIdName}"
  ensure (Llm.Request.planRequestedModel plan == "gpt-syn-chat"
      && Llm.Request.planRequestedModel plan == admittedSummary.requestedModel)
    s!"openai plan: requested model {Llm.Request.planRequestedModel plan}, expected {admittedSummary.requestedModel}"
  ensure (Llm.Request.planUpstreamModel plan == "gpt-syn-chat"
      && Llm.Request.planUpstreamModel plan == admittedSummary.requestedModel)
    s!"openai plan: absent upstreamModel resolved to {Llm.Request.planUpstreamModel plan}, expected requested model {admittedSummary.requestedModel}"
  ensure (Llm.Request.planMode plan == .finite
      && Llm.Request.planMode plan == admittedSummary.mode)
    s!"openai plan: mode {repr (Llm.Request.planMode plan)}, expected {repr admittedSummary.mode}"
  ensure (Origin.render (Llm.Request.planOrigin plan) == mainOrigin
      && Origin.render (Llm.Request.planOrigin plan) == Origin.render deployment.origin)
    s!"openai plan: origin {Origin.render (Llm.Request.planOrigin plan)}, expected {Origin.render deployment.origin}"
  ensure (Llm.Request.planApiVersion plan == deployment.apiVersion
      && Llm.Request.planApiVersion plan == none)
    s!"openai plan: apiVersion {repr (Llm.Request.planApiVersion plan)}, expected {repr deployment.apiVersion}"
  ensure (credentialRefLabel (Llm.Request.planCredentialRef plan) == mainCredRef
      && credentialRefLabel (Llm.Request.planCredentialRef plan)
        == credentialRefLabel deployment.credentialRef)
    s!"openai plan: credentialRef {credentialRefLabel (Llm.Request.planCredentialRef plan)}, expected {credentialRefLabel deployment.credentialRef}"
  ensure (Llm.Request.planUsageRole plan == .owner
      && Llm.Request.planUsageRole plan == deployment.usageRole)
    s!"openai plan: usageRole {repr (Llm.Request.planUsageRole plan)}, expected {repr deployment.usageRole}"
  ensure (Llm.Request.planBodyBytesCount plan == body.toUTF8.size
      && Llm.Request.planBodyBytesCount plan == admittedSummary.bodyBytesCount)
    s!"openai plan: bodyBytesCount {Llm.Request.planBodyBytesCount plan}, expected {body.toUTF8.size}"
  let plannedSummary := Llm.Request.planSummary plan
  ensure (plannedSummary.provider == openai
      && ProviderId.value plannedSummary.provider == "openai"
      && plannedSummary.operation == .chatCompletions
      && plannedSummary.requestedModel == admittedSummary.requestedModel
      && plannedSummary.mode == admittedSummary.mode
      && plannedSummary.bodyBytesCount == admittedSummary.bodyBytesCount
      && plannedSummary.nativeHeaderCount == admittedSummary.nativeHeaderCount)
    s!"openai plan: summary {repr plannedSummary}, expected admitted summary {repr admittedSummary}"

  -- Stream mode binding against the same deployment.
  let streamBody :=
    "{\"model\":\"gpt-syn-chat\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai plan stream prompt\"}]}"
  let streamAdmitted ← admitBody openai streamBody
  let streamSummary := Llm.Request.summary streamAdmitted
  ensure (streamSummary.mode == .stream
      && streamSummary.bodyBytesCount == streamBody.toUTF8.size)
    s!"stream admission binding control failed: {repr streamSummary}"
  let streamPlan ← expectOk "openai stream plan" (Llm.Request.plan registry streamAdmitted)
  ensure (Llm.Request.planMode streamPlan == .stream
      && Llm.Request.planMode streamPlan == streamSummary.mode)
    s!"openai stream plan: mode {repr (Llm.Request.planMode streamPlan)}, expected {repr streamSummary.mode}"
  ensure (Llm.Request.planBodyBytesCount streamPlan == streamBody.toUTF8.size
      && Llm.Request.planBodyBytesCount streamPlan == streamSummary.bodyBytesCount)
    s!"openai stream plan: bodyBytesCount {Llm.Request.planBodyBytesCount streamPlan}, expected {streamBody.toUTF8.size}"
  ensure (DeploymentId.value (Llm.Request.planDeploymentId streamPlan)
      == DeploymentId.value deployment.id)
    "openai stream plan: deployment id differs from selected deployment"

  -- A deployment with a synthetic API version flows through the accessor unchanged.
  let versionedIdName := "deploy-syn-openai-versioned"
  let versionedModel := "gpt-syn-chat-versioned"
  let versionedApi := "2024-syn-01"
  let versionedDeployment ← mkDeployment versionedIdName openai .chatCompletions
    versionedModel none mainOrigin mainCredRef (some versionedApi)
  let versionedRegistry ← expectOk "versioned registry"
    (DeploymentRegistry.ofList [versionedDeployment])
  let versionedBody :=
    "{\"model\":\"gpt-syn-chat-versioned\",\"messages\":[{\"role\":\"user\",\"content\":\"synthetic openai versioned prompt\"}]}"
  let versionedAdmitted ← admitBody openai versionedBody
  let versionedSummary := Llm.Request.summary versionedAdmitted
  let versionedPlan ← expectOk "openai versioned plan"
    (Llm.Request.plan versionedRegistry versionedAdmitted)
  ensure (DeploymentId.value (Llm.Request.planDeploymentId versionedPlan) == versionedIdName)
    s!"openai versioned plan: deployment id {DeploymentId.value (Llm.Request.planDeploymentId versionedPlan)}, expected {versionedIdName}"
  ensure (Llm.Request.planRequestedModel versionedPlan == versionedModel
      && Llm.Request.planRequestedModel versionedPlan == versionedSummary.requestedModel)
    s!"openai versioned plan: requested model {Llm.Request.planRequestedModel versionedPlan}, expected {versionedModel}"
  ensure (Llm.Request.planUpstreamModel versionedPlan == versionedModel)
    s!"openai versioned plan: upstream model {Llm.Request.planUpstreamModel versionedPlan}, expected {versionedModel}"
  ensure (Llm.Request.planApiVersion versionedPlan == some versionedApi
      && Llm.Request.planApiVersion versionedPlan == versionedDeployment.apiVersion)
    s!"openai versioned plan: apiVersion {repr (Llm.Request.planApiVersion versionedPlan)}, expected {repr versionedDeployment.apiVersion}"
  ensure (Origin.render (Llm.Request.planOrigin versionedPlan)
      == Origin.render versionedDeployment.origin)
    "openai versioned plan: origin differs from deployment origin"
  ensure (credentialRefLabel (Llm.Request.planCredentialRef versionedPlan)
      == credentialRefLabel versionedDeployment.credentialRef)
    "openai versioned plan: credentialRef differs from deployment credentialRef"
  ensure (Llm.Request.planBodyBytesCount versionedPlan == versionedBody.toUTF8.size
      && Llm.Request.planBodyBytesCount versionedPlan == versionedSummary.bodyBytesCount)
    "openai versioned plan: bodyBytesCount differs from admitted body size"

  -- Equal upstream model is accepted.
  let equalDeployment ← mkDeployment "deploy-syn-openai-equal" openai .chatCompletions
    "gpt-syn-chat" (some "gpt-syn-chat") mainOrigin mainCredRef none
  let equalRegistry ← expectOk "equal registry"
    (DeploymentRegistry.ofList [equalDeployment])
  let equalPlan ← expectOk "openai equal upstream model plan"
    (Llm.Request.plan equalRegistry admitted)
  ensure (DeploymentId.value (Llm.Request.planDeploymentId equalPlan)
      == DeploymentId.value equalDeployment.id)
    "openai equal upstream plan: deployment id differs"
  ensure (Llm.Request.planUpstreamModel equalPlan == "gpt-syn-chat"
      && Llm.Request.planUpstreamModel equalPlan == admittedSummary.requestedModel)
    s!"openai equal upstream plan: upstream model {Llm.Request.planUpstreamModel equalPlan}, expected {admittedSummary.requestedModel}"

  -- Differing upstream model is refused.
  let rewriteDeployment ← mkDeployment "deploy-syn-openai-rewrite" openai .chatCompletions
    "gpt-syn-chat" (some "gpt-syn-rewritten") mainOrigin mainCredRef none
  let rewriteRegistry ← expectOk "rewrite registry"
    (DeploymentRegistry.ofList [rewriteDeployment])
  expectRefusal "openai model rewrite"
    (Llm.Request.plan rewriteRegistry admitted) .modelRewriteUnsupported none

  -- Missing deployment is refused.
  expectRefusal "openai missing deployment"
    (Llm.Request.plan versionedRegistry admitted) .deploymentNotFound none

  -- A deployment for a different provider is not selected.
  let wrongProviderDeployment ← mkDeployment "deploy-syn-wrong-provider"
    ProviderId.deepSeek .chatCompletions "gpt-syn-chat" none mainOrigin mainCredRef none
  let wrongProviderRegistry ← expectOk "wrong provider registry"
    (DeploymentRegistry.ofList [wrongProviderDeployment])
  expectRefusal "openai plan against wrong-provider deployment"
    (Llm.Request.plan wrongProviderRegistry admitted) .deploymentNotFound none

  -- A deployment for a different operation is not selected.
  let wrongOperationDeployment ← mkDeployment "deploy-syn-wrong-operation"
    openai .responses "gpt-syn-chat" none mainOrigin mainCredRef none
  let wrongOperationRegistry ← expectOk "wrong operation registry"
    (DeploymentRegistry.ofList [wrongOperationDeployment])
  expectRefusal "openai plan against wrong-operation deployment"
    (Llm.Request.plan wrongOperationRegistry admitted) .deploymentNotFound none

  -- A DeepSeek request still plans through `Llm.Request.plan`.
  let deepseekBody := "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"
  let deepseekAdmitted ← admitBody ProviderId.deepSeek deepseekBody
  let deepseekSummary := Llm.Request.summary deepseekAdmitted
  ensure (deepseekSummary.provider == ProviderId.deepSeek
      && deepseekSummary.requestedModel == "deepseek-chat"
      && deepseekSummary.mode == .finite
      && deepseekSummary.bodyBytesCount == deepseekBody.toUTF8.size)
    s!"deepseek admission binding control failed: {repr deepseekSummary}"
  let deepseekDeployment ← mkDeployment "deploy-syn-deepseek" ProviderId.deepSeek
    .chatCompletions "deepseek-chat" none mainOrigin "env:SYNTHETIC_DEEPSEEK_KEY" none
  let deepseekRegistry ← expectOk "deepseek registry"
    (DeploymentRegistry.ofList [deepseekDeployment])
  let deepseekPlan ← expectOk "deepseek plan via Request.plan"
    (Llm.Request.plan deepseekRegistry deepseekAdmitted)
  ensure (DeploymentId.value (Llm.Request.planDeploymentId deepseekPlan)
      == DeploymentId.value deepseekDeployment.id)
    "deepseek plan: deployment id differs from selected deployment"
  ensure (Llm.Request.planRequestedModel deepseekPlan == "deepseek-chat"
      && Llm.Request.planRequestedModel deepseekPlan == deepseekSummary.requestedModel)
    "deepseek plan: requested model differs from admitted summary"
  ensure (Llm.Request.planUpstreamModel deepseekPlan == "deepseek-chat"
      && Llm.Request.planUpstreamModel deepseekPlan == deepseekSummary.requestedModel)
    "deepseek plan: absent upstreamModel did not resolve to requested model"
  ensure (Llm.Request.planMode deepseekPlan == .finite
      && Llm.Request.planMode deepseekPlan == deepseekSummary.mode)
    "deepseek plan: mode differs from admitted summary"
  ensure (Origin.render (Llm.Request.planOrigin deepseekPlan)
      == Origin.render deepseekDeployment.origin)
    "deepseek plan: origin differs from deployment origin"
  ensure (Llm.Request.planApiVersion deepseekPlan == deepseekDeployment.apiVersion
      && Llm.Request.planApiVersion deepseekPlan == none)
    "deepseek plan: apiVersion differs from deployment apiVersion"
  ensure (credentialRefLabel (Llm.Request.planCredentialRef deepseekPlan)
      == credentialRefLabel deepseekDeployment.credentialRef)
    "deepseek plan: credentialRef differs from deployment credentialRef"
  ensure (Llm.Request.planUsageRole deepseekPlan == deepseekDeployment.usageRole)
    "deepseek plan: usageRole differs from deployment usageRole"
  ensure (Llm.Request.planBodyBytesCount deepseekPlan == deepseekBody.toUTF8.size
      && Llm.Request.planBodyBytesCount deepseekPlan == deepseekSummary.bodyBytesCount)
    "deepseek plan: bodyBytesCount differs from admitted body size"
  expectRefusal "deepseek request against openai registry"
    (Llm.Request.plan registry deepseekAdmitted) .deploymentNotFound none

  IO.println "C16b: PASS"
