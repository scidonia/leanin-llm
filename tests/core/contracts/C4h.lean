import Llm

open Llm
open Llm.Error
open Llm.Limits
open Llm.Deployment

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def hasSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def requireDeploymentId (name : String) : IO DeploymentId := do
  match DeploymentId.ofString name with
  | .ok id => pure id
  | .error e =>
      throw <| IO.userError
        s!"deployment id {repr name}: rejected as {e.code.wireName} param {repr e.param}"

def requireOrigin (text : String) : IO Origin := do
  match Origin.ofString text with
  | .ok origin => pure origin
  | .error e =>
      throw <| IO.userError
        s!"origin {repr text}: rejected as {e.code.wireName} param {repr e.param}"

def requireCredentialRef (label : String) : IO CredentialRef := do
  match CredentialRef.ofString label with
  | .ok ref => pure ref
  | .error e =>
      throw <| IO.userError
        s!"credential reference {repr label}: rejected as {e.code.wireName} param {repr e.param}"

def writeProbe (dir : System.FilePath) (name src : String) : IO System.FilePath := do
  let path := System.FilePath.mk (dir.toString ++ "/" ++ name ++ ".lean")
  IO.FS.writeFile path src
  pure path

def runLean (dir : System.FilePath) (path : System.FilePath) : IO IO.Process.Output :=
  IO.Process.output {
    cmd := "lean"
    args := #[path.toString]
    cwd := some dir
    inheritEnv := true
  }

def probeScaffoldPrefix : String :=
  "import Llm\n\n" ++
  "def probe : Bool :=\n" ++
  "  match Llm.Deployment.Origin.ofString \"https://api.deepseek.com\" with\n" ++
  "  | .error _ => false\n" ++
  "  | .ok origin =>\n" ++
  "    match Llm.Deployment.DeploymentId.ofString \"one\" with\n" ++
  "    | .error _ => false\n" ++
  "    | .ok id =>\n" ++
  "      match Llm.Deployment.CredentialRef.ofString \"env:DEEPSEEK_PROD_KEY\" with\n" ++
  "      | .error _ => false\n" ++
  "      | .ok ref =>\n" ++
  "        let d : Llm.Deployment.Deployment :=\n" ++
  "          { id := id, provider := Llm.Deployment.ProviderId.deepSeek,\n" ++
  "            operation := .chatCompletions, requestedModel := \"deepseek-chat\",\n" ++
  "            upstreamModel := none, origin := origin, apiVersion := none,\n" ++
  "            credentialRef := ref, usageRole := .owner }\n" ++
  "        match Llm.Deployment.DeploymentRegistry.ofList [d] with\n" ++
  "        | .error _ => false\n" ++
  "        | .ok registry =>\n" ++
  "          match Llm.Request.admit Llm.Limits.RequestLimits.default\n" ++
  "              { provider := Llm.Deployment.ProviderId.deepSeek,\n" ++
  "                operation := .chatCompletions,\n" ++
  "                body := r#\"{\"model\":\"deepseek-chat\",\"messages\":[{}]}\"#.toUTF8 } with\n" ++
  "          | .error _ => false\n" ++
  "          | .ok r =>\n" ++
  "            match Llm.DeepSeek.plan registry r with\n" ++
  "            | .error _ => false\n" ++
  "            | .ok p =>\n" ++
  "              match Llm.DeepSeek.Credential.ofSecret \"synthetic-secret-123\" with\n" ++
  "              | .error _ => false\n" ++
  "              | .ok c =>\n" ++
  "                let provider := Llm.Deployment.ProviderId.deepSeek\n" ++
  "                "

def probeSource (branch : String) : String :=
  probeScaffoldPrefix ++ branch ++ "\n"

def affirmativeSource : String :=
  "import Llm\n\n" ++
  "def probe (r : Llm.Request.ValidatedRequest) (p : Llm.DeepSeek.ExchangePlan) (ref : Llm.Deployment.CredentialRef) : String :=\n" ++
  "  (Llm.Request.summary r).requestedModel ++ Llm.DeepSeek.upstreamModel p ++ Llm.Deployment.credentialRefLabel ref\n\n" ++
  "def credentialProbe : String :=\n" ++
  "  match Llm.DeepSeek.Credential.ofSecret \"synthetic-secret-123\" with\n" ++
  "  | .ok credential => Llm.DeepSeek.Credential.authorizationHeaderValue credential\n" ++
  "  | .error _ => \"\"\n\n" ++
  "def providerProbe : Bool :=\n" ++
  "  match Llm.Deployment.ProviderId.ofString \"other\" with\n" ++
  "  | .ok provider =>\n" ++
  "      Llm.Deployment.ProviderId.value provider == \"other\"\n" ++
  "        && Llm.Deployment.ProviderId.value Llm.Deployment.ProviderId.deepSeek == \"deepseek\"\n" ++
  "        && !(provider == Llm.Deployment.ProviderId.deepSeek)\n" ++
  "        && (Llm.Deployment.ProviderId.deepSeek == Llm.Deployment.ProviderId.deepSeek)\n" ++
  "        && (s!\"{repr provider}\").length > 0\n" ++
  "  | .error _ => false\n"

def negativeProbes : List (String × String × String) := [
  ("sealedBodyBytes", "Llm.Request.sealedBodyBytes r |>.isEmpty",
    "Llm.Request.sealedBodyBytes"),
  ("requestBodyBytes", "Llm.Request.bodyBytes r |>.isEmpty",
    "Llm.Request.bodyBytes"),
  ("requestBody", "Llm.Request.body r |>.isEmpty", "Llm.Request.body"),
  ("sealedBody", "Llm.Request.sealedBody r |>.isEmpty", "Llm.Request.sealedBody"),
  ("rawBody", "Llm.Request.rawBody r |>.isEmpty", "Llm.Request.rawBody"),
  ("unsealBody", "Llm.Request.unsealBody r |>.isEmpty", "Llm.Request.unsealBody"),
  ("bodyValue", "r.bodyValue.isEmpty", "bodyValue"),
  ("body", "r.body.isEmpty", "body"),
  ("summaryValue",
    "r.summaryValue.provider == Llm.Deployment.ProviderId.deepSeek",
    "summaryValue"),
  ("requestPatternProjection", "(let ⟨_, _⟩ := r; true)",
    "not an inductive type"),
  ("requestRepr", "(repr r).length > 0", "Repr"),
  ("requestToString", "(toString r).length > 0", "ToString"),
  ("requestConstruct",
    "(let _c : Llm.Request.ValidatedRequest := { summaryValue := Llm.Request.summary r, bodyValue := ByteArray.empty }; true)",
    "structure"),
  ("deepSeekBodyBytes", "Llm.DeepSeek.bodyBytes p |>.isEmpty",
    "Llm.DeepSeek.bodyBytes"),
  ("planBodyBytesNamed", "Llm.DeepSeek.planBodyBytes p == 0",
    "Llm.DeepSeek.planBodyBytes"),
  ("deepSeekPlanBody", "Llm.DeepSeek.planBody p |>.isEmpty",
    "Llm.DeepSeek.planBody"),
  ("exchangePlanBody", "Llm.DeepSeek.exchangePlanBody p |>.isEmpty",
    "Llm.DeepSeek.exchangePlanBody"),
  ("planSummaryValue", "p.summaryValue == p.summaryValue", "summaryValue"),
  ("planDeploymentValue", "p.deploymentValue == p.deploymentValue", "deploymentValue"),
  ("planRequestValue", "p.requestValue == p.requestValue", "requestValue"),
  ("planBodyValue", "p.bodyValue == p.bodyValue", "bodyValue"),
  ("planBodyBytesField", "p.bodyBytes.isEmpty", "bodyBytes"),
  ("planBodyField", "p.body.isEmpty", "body"),
  ("planPatternProjection", "(let ⟨_, _, _, _⟩ := p; true)",
    "not an inductive type"),
  ("planRepr", "(repr p).length > 0", "Repr"),
  ("planToString", "(toString p).length > 0", "ToString"),
  ("planConstruct",
    "(let _p : Llm.DeepSeek.ExchangePlan := { requestValue := r, deploymentValue := d, upstreamModelValue := \"deepseek-chat\" }; true)",
    "structure"),
  ("credentialSecretValue", "c.secretValue == \"x\"", "secretValue"),
  ("credentialPatternProjection", "(let ⟨_⟩ := c; true)",
    "not an inductive type"),
  ("credentialRepr", "(repr c).length > 0", "Repr"),
  ("credentialToString", "(toString c).length > 0", "ToString"),
  ("credentialConstruct",
    "(let _c : Llm.DeepSeek.Credential := { secretValue := \"x\" }; true)",
    "structure"),
  ("credentialRefLabelValue", "ref.labelValue == \"x\"", "labelValue"),
  ("credentialRefPatternProjection", "(let ⟨_⟩ := ref; true)",
    "not an inductive type"),
  ("credentialRefRepr", "(repr ref).length > 0", "Repr"),
  ("credentialRefToString", "(toString ref).length > 0", "ToString"),
  ("credentialRefConstruct",
    "(let _r : Llm.Deployment.CredentialRef := { labelValue := \"x\" }; true)",
    "structure"),
  ("providerIdMk",
    "(Llm.Deployment.ProviderId.mk \"\" == Llm.Deployment.ProviderId.deepSeek)",
    "ProviderId.mk"),
  ("providerIdStructureImpl",
    "(let _p : Llm.Deployment.ProviderId := { impl := \"x\" }; true)",
    "structure"),
  ("providerIdStructureValueValue",
    "(let _p : Llm.Deployment.ProviderId := { valueValue := \"x\" }; true)",
    "structure"),
  ("providerIdFieldImpl", "provider.impl == \"x\"", "impl"),
  ("providerIdFieldValueValue", "provider.valueValue == \"x\"", "valueValue"),
  ("providerIdPatternProjection", "(let ⟨_⟩ := provider; true)",
    "not an inductive type")
]

def isOpenChar (c : Char) : Bool :=
  c == '(' || c == '[' || c == '{'

def isCloseChar (c : Char) : Bool :=
  c == ')' || c == ']' || c == '}'

def headerBeforeAssign (s : String) : String :=
  let cs := s.toList
  let rec go (cs : List Char) (depth : Nat) (idx : Nat) : Nat :=
    match cs with
    | [] => idx
    | c :: rest =>
        if isOpenChar c then go rest (depth + 1) (idx + 1)
        else if isCloseChar c then go rest (depth - 1) (idx + 1)
        else if c == ':' && depth == 0 then
          match rest with
          | '=' :: _ => idx
          | _ => go rest depth (idx + 1)
        else go rest depth (idx + 1)
  String.ofList (cs.take (go cs 0 0))

def returnPortion (header : String) : String :=
  let cs := (headerBeforeAssign header).toList
  let rec go (cs : List Char) (depth : Nat) (idx : Nat) (last : Option Nat) : Option Nat :=
    match cs with
    | [] => last
    | c :: rest =>
        if isOpenChar c then go rest (depth + 1) (idx + 1) last
        else if isCloseChar c then go rest (depth - 1) (idx + 1) last
        else if c == ':' && depth == 0 then
          go rest depth (idx + 1) (some (idx + 1))
        else go rest depth (idx + 1) last
  match go cs 0 0 none with
  | some start => String.ofList (cs.drop start)
  | none => ""

def declarationHeaders (source : String) : List String :=
  let rec collect (lines : List String) (current : Option String) (acc : List String) :
      List String :=
    match lines with
    | [] =>
        match current with
        | some header => header :: acc
        | none => acc
    | line :: rest =>
        let indented := line.startsWith " " || line.startsWith "\t" || line.isEmpty
        if indented then
          match current with
          | some header => collect rest (some (header ++ "\n" ++ line)) acc
          | none => collect rest none acc
        else
          let acc' :=
            match current with
            | some header => header :: acc
            | none => acc
          let isDecl := line.startsWith "def " || line.startsWith "abbrev "
            || line.startsWith "private def " || line.startsWith "private abbrev "
            || line.startsWith "protected def "
            || line.startsWith "noncomputable def "
            || (line.startsWith "@[" && (line.splitOn " def ").length > 1)
          if isDecl then collect rest (some line) acc'
          else collect rest none acc'
  collect (source.splitOn "\n") none []

def isRawByteContainer (signature : String) : Bool :=
  signature.contains "ByteArray"
    || signature.contains "Array UInt8"
    || signature.contains "List UInt8"

def flaggedExtractors (source : String) : List String :=
  (declarationHeaders source).filter (fun header =>
    let isPublic := !(header.startsWith "private ")
    let takesSealed := header.contains "ValidatedRequest"
      || header.contains "ExchangePlan"
    let returnsBytes := isRawByteContainer (returnPortion header)
    isPublic && takesSealed && returnsBytes)

def main : IO Unit := do
  let body := "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"
  let input : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := body.toUTF8
    nativeHeaders := []
  }
  let request ←
    match Llm.Request.admit RequestLimits.default input with
    | .error e =>
        throw <| IO.userError
          s!"admission failed: {e.code.wireName} param {repr e.param}"
    | .ok request => pure request
  let requestSummary := Llm.Request.summary request
  ensure (requestSummary.requestedModel == "deepseek-chat")
    s!"summary requested model: got {repr requestSummary.requestedModel}"

  let refLabel := "env:DEEPSEEK_PROD_KEY"
  let ref ← requireCredentialRef refLabel
  ensure (credentialRefLabel ref == refLabel)
    s!"credential reference label: got {repr (credentialRefLabel ref)}, expected {repr refLabel}"

  let secret := "synthetic-secret-123"
  let credential ←
    match Llm.DeepSeek.Credential.ofSecret secret with
    | .ok credential => pure credential
    | .error e =>
        throw <| IO.userError
          s!"credential fixture: rejected as {e.code.wireName} param {repr e.param}"
  let headerValue := Llm.DeepSeek.Credential.authorizationHeaderValue credential
  ensure (headerValue == "Bearer " ++ secret)
    s!"credential header value: got {repr headerValue}"

  let id ← requireDeploymentId "one"
  let origin ← requireOrigin "https://api.deepseek.com"
  let deployment : Deployment := {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "deepseek-chat"
    upstreamModel := none
    origin := origin
    apiVersion := none
    credentialRef := ref
    usageRole := .owner
  }
  let registry ←
    match DeploymentRegistry.ofList [deployment] with
    | .ok registry => pure registry
    | .error e =>
        throw <| IO.userError
          s!"registry fixture: rejected as {e.code.wireName} param {repr e.param}"
  let plan ←
    match Llm.DeepSeek.plan registry request with
    | .ok plan => pure plan
    | .error e =>
        throw <| IO.userError
          s!"plan fixture: rejected as {e.code.wireName} param {repr e.param}"
  ensure (Llm.DeepSeek.upstreamModel plan == "deepseek-chat")
    s!"plan upstream model: got {repr (Llm.DeepSeek.upstreamModel plan)}"

  let providerOther ←
    match ProviderId.ofString "other" with
    | .ok provider => pure provider
    | .error e =>
        throw <| IO.userError
          s!"provider fixture: rejected as {e.code.wireName} param {repr e.param}"
  ensure (ProviderId.value providerOther == "other")
    s!"provider value: got {repr (ProviderId.value providerOther)}"
  ensure (ProviderId.value ProviderId.deepSeek == "deepseek")
    s!"deepSeek provider value: got {repr (ProviderId.value ProviderId.deepSeek)}"
  ensure (!(providerOther == ProviderId.deepSeek))
    "provider equality: ofString \"other\" equals deepSeek"
  ensure (ProviderId.deepSeek == ProviderId.deepSeek)
    "provider equality: deepSeek differs from itself"
  ensure ((s!"{repr providerOther}").length > 0)
    s!"provider repr: got {repr providerOther}"

  let repoRoot ← IO.currentDir
  let repoRootS := (← IO.FS.realPath repoRoot).toString
  let tmp0 ← IO.FS.createTempDir
  let tmp ← IO.FS.realPath tmp0
  let tmpS := tmp.toString
  try
    ensure (tmpS != repoRootS && !(tmpS.startsWith (repoRootS ++ "/")))
      s!"temporary directory {tmpS} is inside the repository {repoRootS}"

    let affPath ← writeProbe tmp "affirmative" affirmativeSource
    let aff ← runLean tmp affPath
    ensure (aff.exitCode == 0)
      s!"affirmative probe failed with exit {aff.exitCode}\nstdout:\n{aff.stdout}\nstderr:\n{aff.stderr}"

    for (name, branch, token) in negativeProbes do
      let path ← writeProbe tmp name (probeSource branch)
      let out ← runLean tmp path
      let diag := out.stderr ++ out.stdout
      ensure (out.exitCode != 0)
        s!"negative probe {name} compiled with exit 0\ndiagnostic:\n{diag}"
      ensure (hasSubstr diag token)
        s!"negative probe {name} diagnostic did not name {repr token}\nstdout:\n{out.stdout}\nstderr:\n{out.stderr}"
      ensure (!(hasSubstr diag "unknown module") && !(hasSubstr diag "Unknown module"))
        s!"negative probe {name} reported an unknown module\nstdout:\n{out.stdout}\nstderr:\n{out.stderr}"
      ensure (!(hasSubstr diag "Unknown identifier `Llm.Request`"))
        s!"negative probe {name} reported unknown identifier Llm.Request\nstdout:\n{out.stdout}\nstderr:\n{out.stderr}"
      ensure (!(hasSubstr diag "Unknown identifier `Llm.DeepSeek`"))
        s!"negative probe {name} reported unknown identifier Llm.DeepSeek\nstdout:\n{out.stdout}\nstderr:\n{out.stderr}"
      ensure (!(hasSubstr diag "Unknown identifier `Llm.Deployment`"))
        s!"negative probe {name} reported unknown identifier Llm.Deployment\nstdout:\n{out.stdout}\nstderr:\n{out.stderr}"

    let plantedSource :=
      "def leakedBody (r : ValidatedRequest) : ByteArray := ByteArray.empty\n\n" ++
      "def summaryProbe (r : ValidatedRequest) : RequestSummary := summary r\n"
    let plantedFlags := flaggedExtractors plantedSource
    ensure (plantedFlags.length == 1 && plantedFlags.any (fun header => header.contains "leakedBody"))
      s!"planted control: detector did not flag leakedBody exactly once; flags={repr plantedFlags}"
    ensure (!(plantedFlags.any (fun header => header.contains "summaryProbe")))
      s!"planted control: detector flagged benign summaryProbe; flags={repr plantedFlags}"

    let allPaths ← (System.FilePath.mk "Llm").walkDir
    let leanFiles := allPaths.toList.filter (fun path => path.toString.endsWith ".lean")
    let scanned := leanFiles.map (fun path => path.toString)
    ensure (!scanned.isEmpty)
      "public-declaration census found no Lean files under Llm/"
    ensure (scanned.contains "Llm/Request.lean")
      s!"public-declaration census did not include Llm/Request.lean: {repr scanned}"
    ensure (scanned.contains "Llm/DeepSeek/Plan.lean")
      s!"public-declaration census did not include Llm/DeepSeek/Plan.lean: {repr scanned}"
    for path in leanFiles do
      let source ← IO.FS.readFile path
      let flags := flaggedExtractors source
      ensure (flags.isEmpty)
        s!"{path.toString}: public declaration takes sealed type and returns raw body bytes: {repr flags}"
  finally
    IO.FS.removeDirAll tmp

  IO.println "C4h: PASS"
