import Llm

open Llm.Error
open Llm.Limits
open Llm.Deployment

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def expectCode {α : Type} (name : String) (res : Except Error α)
    (code : ErrorCode) (param : Option String := none) : IO Unit := do
  match res with
  | .ok _ => throw <| IO.userError s!"{name}: expected {code.wireName}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected {code.wireName}, got {e.code.wireName}"
      ensure (e.param == param)
        s!"{name}: expected param {repr param}, got {repr e.param}"

def requireProvider (name : String) : IO ProviderId := do
  match ProviderId.ofString name with
  | .ok provider => pure provider
  | .error e => throw <| IO.userError s!"provider {name}: rejected as {e.code.wireName}"

def requireOrigin (text : String) : IO Origin := do
  match Origin.ofString text with
  | .ok origin => pure origin
  | .error e => throw <| IO.userError s!"origin {text}: rejected as {e.code.wireName}"

def requireDeploymentId (name : String) : IO DeploymentId := do
  match DeploymentId.ofString name with
  | .ok id => pure id
  | .error e => throw <| IO.userError s!"deployment id {name}: rejected as {e.code.wireName}"

def requireCredentialRef (label : String) : IO CredentialRef := do
  match CredentialRef.ofString label with
  | .ok ref => pure ref
  | .error e =>
      throw <| IO.userError s!"credential ref {label}: rejected as {e.code.wireName}"

def makeDeployment (idText : String) (provider : ProviderId) (operation : Operation)
    (requestedModel : String) (upstreamModel : Option String) (originText : String)
    (apiVersion : Option String) (refLabel : String) (role : UsageRole) : IO Deployment := do
  let id ← requireDeploymentId idText
  let origin ← requireOrigin originText
  let credentialRef ← requireCredentialRef refLabel
  pure {
    id := id
    provider := provider
    operation := operation
    requestedModel := requestedModel
    upstreamModel := upstreamModel
    origin := origin
    apiVersion := apiVersion
    credentialRef := credentialRef
    usageRole := role
  }

def messageList : String :=
  "[{\"role\":\"user\",\"content\":\"hi\"}]"

def requestBody (model : String) (stream : Bool) : String :=
  "{\"model\":\"" ++ model ++ "\",\"stream\":"
    ++ (if stream then "true" else "false")
    ++ ",\"messages\":" ++ messageList ++ "}"

def admitBody (body : String) : IO Llm.Request.ValidatedRequest := do
  let input : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := body.toUTF8
    nativeHeaders := []
  }
  match Llm.Request.admit RequestLimits.default input with
  | .ok request => pure request
  | .error e =>
      throw <| IO.userError s!"admission failed: {e.code.wireName} param {repr e.param}"

def isRawByteContainer (signature : String) : Bool :=
  signature.contains "ByteArray"
    || signature.contains "Array UInt8"
    || signature.contains "List UInt8"

def declarationSignatures (source : String) : List String :=
  let rec collect (lines : List String) (current : Option String) (acc : List String) :
      List String :=
    match lines with
    | [] =>
        match current with
        | some signature => signature :: acc
        | none => acc
    | line :: rest =>
        let isContinuation := line.startsWith " " || line.startsWith "\t"
        if isContinuation then
          match current with
          | some signature =>
              collect rest (some (signature ++ "\n" ++ line)) acc
          | none => collect rest none acc
        else
          let acc' :=
            match current with
            | some signature => signature :: acc
            | none => acc
          let startsDecl := line.startsWith "def " || line.startsWith "abbrev "
            || line.startsWith "noncomputable def " || line.startsWith "protected def "
          if startsDecl then collect rest (some line) acc'
          else collect rest none acc'
  collect (source.splitOn "\n") none []

def checkNoPublicByteExtractor (path : String) : IO Unit := do
  let source ← IO.FS.readFile path
  for signature in declarationSignatures source do
    let touchesSealed := signature.contains "ValidatedRequest"
      || signature.contains "ExchangePlan"
    if touchesSealed && isRawByteContainer signature then
      throw <| IO.userError
        s!"{path}: public declaration returns raw body bytes: {signature}"

def expectPlan (name : String) (res : Except Error Llm.DeepSeek.ExchangePlan) :
    IO Llm.DeepSeek.ExchangePlan := do
  match res with
  | .ok plan => pure plan
  | .error e =>
      throw <| IO.userError s!"{name}: expected plan, got {e.code.wireName} param {repr e.param}"

def main : IO Unit := do
  -- Origin validation and canonical rendering.
  let validOrigins : List (String × String) := [
    ("https://api.deepseek.com", "https://api.deepseek.com"),
    ("https://api.deepseek.com:8443", "https://api.deepseek.com:8443"),
    ("https://api.deepseek.com:1", "https://api.deepseek.com:1"),
    ("https://api.deepseek.com:65535", "https://api.deepseek.com:65535"),
    ("https://api.deepseek.com:080", "https://api.deepseek.com:80"),
    ("https://localhost", "https://localhost"),
    ("https://127.0.0.1:443", "https://127.0.0.1:443"),
    ("https://a-b.c-d.example", "https://a-b.c-d.example")
  ]
  for (input, expected) in validOrigins do
    let origin ← requireOrigin input
    ensure (Origin.render origin == expected)
      s!"origin render {input}: got {Origin.render origin}, expected {expected}"
    pure ()

  let invalidOrigins : List String := [
    "",
    "http://api.deepseek.com",
    "HTTPS://api.deepseek.com",
    "https://",
    "https:///path",
    "https://api.deepseek.com/",
    "https://api.deepseek.com/v1",
    "https://api.deepseek.com?x=1",
    "https://api.deepseek.com#frag",
    "https://user@api.deepseek.com",
    "https://user:pass@api.deepseek.com",
    "https://api.deepseek.com:0",
    "https://api.deepseek.com:65536",
    "https://api.deepseek.com:abc",
    "https://api.deepseek.com:",
    "https://api.deepseek.com:80:90",
    "https://api.deepseek.com: 80",
    "https://api .deepseek.com",
    "https://api.deepseek.com ",
    " https://api.deepseek.com",
    "https://-bad.example",
    "https://bad-.example",
    "https://bad..example",
    "https://.example",
    "https://example.",
    "https://api.deepseek.com\n",
    "https://héllo.example"
  ]
  for input in invalidOrigins do
    expectCode s!"origin {input}" (Origin.ofString input) .invalidOrigin (some "origin")
    pure ()

  -- Deployment identifiers.
  let deploymentId ← requireDeploymentId "deploy-1"
  ensure (DeploymentId.value deploymentId == "deploy-1") "deployment id value"
  for bad in ["", "bad id", "bad/id"] do
    expectCode s!"deployment id {bad}" (DeploymentId.ofString bad)
      .invalidParameter (some "id")
    pure ()

  -- Credential reference labels are non-empty, bounded, visible ASCII and non-secret.
  let credentialRef ← requireCredentialRef "env:DEEPSEEK_PROD_KEY"
  ensure (credentialRefLabel credentialRef == "env:DEEPSEEK_PROD_KEY")
    "credential ref label"
  for bad in ["", "has space", "line\nbreak", "ref-é"] do
    expectCode s!"credential ref {bad}" (CredentialRef.ofString bad)
      .invalidCredentialRef (some "credentialRef")
    pure ()

  -- Credential secret validation and its only projection.
  match Llm.DeepSeek.Credential.ofSecret "synthetic-secret-123" with
  | .error e => throw <| IO.userError s!"credential rejected: {e.code.wireName}"
  | .ok credential =>
      ensure (Llm.DeepSeek.Credential.authorizationHeaderValue credential
          == "Bearer synthetic-secret-123")
        "credential authorization header value"
  let nulSecret := "abc" ++ String.ofList [Char.ofNat 0] ++ "def"
  let ctlSecret := "abc" ++ String.ofList [Char.ofNat 7] ++ "def"
  for bad in ["", "has space", "line\nbreak", "carriage\rreturn", "tab\tsecret",
      nulSecret, ctlSecret, "secret-é"] do
    expectCode s!"credential {bad}" (Llm.DeepSeek.Credential.ofSecret bad)
      .invalidCredential
    pure ()

  let providerDeepSeek ← requireProvider "deepseek"
  ensure (providerDeepSeek == ProviderId.deepSeek) "deepseek provider identity"
  let providerOther ← requireProvider "other"

  -- Registry duplicate-key rejection.
  let d1 ← makeDeployment "one" ProviderId.deepSeek .chatCompletions
    "deepseek-chat" none "https://api.deepseek.com" (some "2024-01-01")
    "env:DEEPSEEK_PROD_KEY" .owner
  let d2 ← makeDeployment "two" ProviderId.deepSeek .chatCompletions
    "deepseek-chat" (some "deepseek-chat") "https://api.deepseek.com:8443" none
    "ref-two" .relay
  expectCode "duplicate deployment key"
    (DeploymentRegistry.ofList [d1, d2]) .duplicateDeployment
  let dReasoner ← makeDeployment "three" ProviderId.deepSeek .chatCompletions
    "deepseek-reasoner" none "https://api.deepseek.com" none "ref-three" .owner
  let dResponses ← makeDeployment "four" ProviderId.deepSeek .responses
    "deepseek-chat" none "https://api.deepseek.com" none "ref-four" .owner
  let dOther ← makeDeployment "five" providerOther .chatCompletions
    "deepseek-chat" none "https://api.deepseek.com" none "ref-five" .owner
  let baseRegistry ←
    match DeploymentRegistry.ofList [d1, dReasoner, dResponses, dOther] with
    | .ok registry => pure registry
    | .error e => throw <| IO.userError s!"registry rejected: {e.code.wireName}"
  ensure (DeploymentRegistry.size baseRegistry == 4) "registry size"
  ensure ((DeploymentRegistry.entries baseRegistry).length == 4) "registry entries length"

  -- Invalid API versions are rejected at registry construction.
  let badVersionEmpty ← makeDeployment "bad-empty" ProviderId.deepSeek .chatCompletions
    "m-empty" none "https://api.deepseek.com" (some "") "ref-v" .owner
  let badVersionSpace ← makeDeployment "bad-space" ProviderId.deepSeek .chatCompletions
    "m-space" none "https://api.deepseek.com" (some "bad version") "ref-v" .owner
  let tooLongVersion := String.ofList (List.replicate 65 'a')
  let badVersionLong ← makeDeployment "bad-long" ProviderId.deepSeek .chatCompletions
    "m-long" none "https://api.deepseek.com" (some tooLongVersion) "ref-v" .owner
  for (name, deployment) in
      [("empty", badVersionEmpty), ("space", badVersionSpace), ("long", badVersionLong)] do
    expectCode s!"apiVersion {name}"
      (DeploymentRegistry.ofList [deployment]) .invalidApiVersion (some "apiVersion")
    pure ()

  -- Lookup isolation by provider, operation and requestedModel only.
  let foundChat := DeploymentRegistry.lookup baseRegistry ProviderId.deepSeek
    .chatCompletions "deepseek-chat"
  match foundChat with
  | none => throw <| IO.userError "lookup deepseek-chat failed"
  | some deployment =>
      ensure (DeploymentId.value deployment.id == "one") "lookup deepseek-chat id"
  let foundReasoner := DeploymentRegistry.lookup baseRegistry ProviderId.deepSeek
    .chatCompletions "deepseek-reasoner"
  match foundReasoner with
  | none => throw <| IO.userError "lookup deepseek-reasoner failed"
  | some deployment =>
      ensure (DeploymentId.value deployment.id == "three") "lookup deepseek-reasoner id"
  let foundResponses := DeploymentRegistry.lookup baseRegistry ProviderId.deepSeek
    .responses "deepseek-chat"
  match foundResponses with
  | none => throw <| IO.userError "lookup responses failed"
  | some deployment =>
      ensure (DeploymentId.value deployment.id == "four") "lookup responses id"
  let foundOther := DeploymentRegistry.lookup baseRegistry providerOther
    .chatCompletions "deepseek-chat"
  match foundOther with
  | none => throw <| IO.userError "lookup other provider failed"
  | some deployment =>
      ensure (DeploymentId.value deployment.id == "five") "lookup other provider id"
  ensure ((DeploymentRegistry.lookup baseRegistry ProviderId.deepSeek
      .chatCompletions "unknown-model").isNone) "unknown model lookup"
  ensure ((DeploymentRegistry.lookup baseRegistry ProviderId.deepSeek
      .messages "deepseek-chat").isNone) "wrong operation lookup"
  ensure ((DeploymentRegistry.lookup baseRegistry providerOther
      .chatCompletions "deepseek-reasoner").isNone) "wrong provider lookup"

  -- Lookup never uses upstreamModel as a selector.
  let dRewrite ← makeDeployment "rewrite" ProviderId.deepSeek .chatCompletions
    "requested-model" (some "upstream-model") "https://api.deepseek.com" none
    "ref-rewrite" .owner
  let rewriteRegistry ←
    match DeploymentRegistry.ofList [dRewrite] with
    | .ok registry => pure registry
    | .error e => throw <| IO.userError s!"rewrite registry rejected: {e.code.wireName}"
  ensure ((DeploymentRegistry.lookup rewriteRegistry ProviderId.deepSeek
      .chatCompletions "upstream-model").isNone)
    "lookup must not match upstreamModel"
  match DeploymentRegistry.lookup rewriteRegistry ProviderId.deepSeek
      .chatCompletions "requested-model" with
  | none => throw <| IO.userError "lookup requested-model failed"
  | some deployment =>
      ensure (DeploymentId.value deployment.id == "rewrite") "lookup requested-model id"

  -- Planning binds request summary, deployment, resolved model and config.
  let finiteBody := requestBody "deepseek-chat" false ++ " \n"
  let finiteRequest ← admitBody finiteBody
  let finitePlan ← expectPlan "finite plan"
    (Llm.Request.plan baseRegistry finiteRequest)
  ensure (Llm.Request.planSummary finitePlan == Llm.Request.summary finiteRequest)
    "plan summary equals request summary"
  ensure (DeploymentId.value (Llm.Request.planDeploymentId finitePlan) == "one")
    "plan deployment id"
  ensure (Llm.Request.planRequestedModel finitePlan == "deepseek-chat")
    "plan requested model"
  ensure (Llm.Request.planUpstreamModel finitePlan == "deepseek-chat")
    "plan none resolves to requested model"
  ensure (Llm.Request.planMode finitePlan == .finite) "plan finite mode"
  ensure (Llm.Request.planUsageRole finitePlan == .owner) "plan owner role"
  ensure (Llm.Request.planBodyBytesCount finitePlan == finiteBody.toUTF8.size)
    "plan body byte count"
  ensure (Origin.render (Llm.Request.planOrigin finitePlan) == "https://api.deepseek.com")
    "plan origin"
  ensure (Llm.Request.planApiVersion finitePlan == some "2024-01-01")
    "plan api version"
  ensure (credentialRefLabel (Llm.Request.planCredentialRef finitePlan)
      == "env:DEEPSEEK_PROD_KEY")
    "plan credential ref"
  ensure (Llm.DeepSeek.summary finitePlan == Llm.Request.planSummary finitePlan)
    "DeepSeek re-export summary"
  ensure (DeploymentId.value (Llm.DeepSeek.deploymentId finitePlan)
      == DeploymentId.value (Llm.Request.planDeploymentId finitePlan))
    "DeepSeek re-export deployment id"
  ensure (Llm.DeepSeek.requestedModel finitePlan == Llm.Request.planRequestedModel finitePlan)
    "DeepSeek re-export requested model"
  ensure (Llm.DeepSeek.upstreamModel finitePlan == Llm.Request.planUpstreamModel finitePlan)
    "DeepSeek re-export upstream model"
  ensure (Llm.DeepSeek.mode finitePlan == Llm.Request.planMode finitePlan)
    "DeepSeek re-export mode"
  ensure (Llm.DeepSeek.usageRole finitePlan == Llm.Request.planUsageRole finitePlan)
    "DeepSeek re-export usage role"
  ensure (Llm.DeepSeek.bodyBytesCount finitePlan == Llm.Request.planBodyBytesCount finitePlan)
    "DeepSeek re-export body byte count"
  ensure (Origin.render (Llm.DeepSeek.origin finitePlan)
      == Origin.render (Llm.Request.planOrigin finitePlan))
    "DeepSeek re-export origin"
  ensure (Llm.DeepSeek.apiVersion finitePlan == Llm.Request.planApiVersion finitePlan)
    "DeepSeek re-export api version"
  ensure (credentialRefLabel (Llm.DeepSeek.credentialRef finitePlan)
      == credentialRefLabel (Llm.Request.planCredentialRef finitePlan))
    "DeepSeek re-export credential ref"

  let relayBody := requestBody "deepseek-reasoner" true
  let relayRequest ← admitBody relayBody
  let relayPlan ← expectPlan "relay plan"
    (Llm.DeepSeek.plan baseRegistry relayRequest)
  ensure (Llm.DeepSeek.summary relayPlan == Llm.Request.planSummary relayPlan)
    "DeepSeek plan summary delegation"
  ensure (DeploymentId.value (Llm.DeepSeek.deploymentId relayPlan) == "three")
    "relay plan deployment id"
  ensure (Llm.DeepSeek.requestedModel relayPlan == "deepseek-reasoner")
    "relay plan requested model"
  ensure (Llm.DeepSeek.upstreamModel relayPlan == "deepseek-reasoner")
    "relay plan upstream model"
  ensure (Llm.DeepSeek.mode relayPlan == .stream) "relay plan stream mode"
  ensure (Llm.DeepSeek.usageRole relayPlan == .owner) "relay plan owner role"
  ensure (Llm.DeepSeek.bodyBytesCount relayPlan == relayBody.toUTF8.size)
    "relay plan body byte count"
  ensure (Llm.DeepSeek.apiVersion relayPlan == none) "relay plan no api version"

  -- A deployment with the same explicit upstreamModel resolves to it.
  let sameModelRegistry ←
    match DeploymentRegistry.ofList [
      ← makeDeployment "same-model" ProviderId.deepSeek .chatCompletions
        "same-model" (some "same-model") "https://api.deepseek.com:8443" none
        "relay-ref" .relay
    ] with
    | .ok registry => pure registry
    | .error e => throw <| IO.userError s!"same-model registry rejected: {e.code.wireName}"
  let sameRequest ← admitBody (requestBody "same-model" true)
  let samePlan ← expectPlan "same-model plan"
    (Llm.DeepSeek.plan sameModelRegistry sameRequest)
  ensure (Llm.DeepSeek.upstreamModel samePlan == "same-model")
    "same-model upstream resolution"
  ensure (Llm.DeepSeek.usageRole samePlan == .relay) "same-model relay role"
  ensure (Origin.render (Llm.DeepSeek.origin samePlan) == "https://api.deepseek.com:8443")
    "same-model origin"
  ensure (credentialRefLabel (Llm.DeepSeek.credentialRef samePlan) == "relay-ref")
    "same-model credential ref"

  -- Missing deployment and model rewrite refusal.
  let missingRequest ← admitBody (requestBody "no-such-model" false)
  expectCode "missing deployment"
    (Llm.DeepSeek.plan baseRegistry missingRequest) .deploymentNotFound

  let rewriteRequest ← admitBody (requestBody "requested-model" false)
  expectCode "model rewrite refusal"
    (Llm.DeepSeek.plan rewriteRegistry rewriteRequest) .modelRewriteUnsupported

  -- No exported declaration takes a sealed type and returns raw body bytes.
  for path in ["Llm.lean", "Llm/Request.lean", "Llm/Deployment.lean",
      "Llm/DeepSeek.lean", "Llm/DeepSeek/Plan.lean", "Llm/DeepSeek/Inspect.lean"] do
    checkNoPublicByteExtractor path

  IO.println "plan_check: PASS"
