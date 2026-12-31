import Llm

open Llm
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

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def trimStr (s : String) : String :=
  let dropF := fun (xs : List Char) => List.dropWhile Char.isWhitespace xs
  String.ofList (dropF (List.reverse (dropF (List.reverse s.toList))))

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

def signatureParts (header : String) : String × String :=
  let text := headerBeforeAssign header
  let cs := text.toList
  let rec findColon (cs : List Char) (depth : Nat) (idx : Nat) (last : Option Nat) :
      Option Nat :=
    match cs with
    | [] => last
    | c :: rest =>
        if isOpenChar c then findColon rest (depth + 1) (idx + 1) last
        else if isCloseChar c then findColon rest (depth - 1) (idx + 1) last
        else if c == ':' && depth == 0 then
          findColon rest depth (idx + 1) (some (idx + 1))
        else findColon rest depth (idx + 1) last
  match findColon cs 0 0 none with
  | some after => (String.ofList (cs.take (after - 1)), String.ofList (cs.drop after))
  | none => (text, "")

def paramsPortion (header : String) : String := (signatureParts header).1

def returnPortion (header : String) : String := (signatureParts header).2

def normalizeWs (s : String) : String :=
  let rec go (cs : List Char) (inWs : Bool) (acc : List Char) : List Char :=
    match cs with
    | [] => acc.reverse
    | c :: rest =>
        if c.isWhitespace then
          if inWs then go rest true acc else go rest true (' ' :: acc)
        else go rest false (c :: acc)
  trimStr (String.ofList (go s.toList false []))

def isIdentChar (c : Char) : Bool :=
  c.isAlpha || c.isDigit || c == '_'

def identTokens (s : String) : List String :=
  let rec go (cs : List Char) (current : List Char) (acc : List String) : List String :=
    match cs with
    | [] =>
        let acc' := if current.isEmpty then acc else String.ofList current.reverse :: acc
        acc'.reverse
    | c :: rest =>
        if isIdentChar c then go rest (c :: current) acc
        else
          let acc' := if current.isEmpty then acc else String.ofList current.reverse :: acc
          go rest [] acc'
  go s.toList [] []

def containsIdent (hay needle : String) : Bool :=
  (identTokens hay).contains needle

def declarationBlocks (source : String) : List String :=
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

def isPublicBlock (block : String) : Bool :=
  let first := (block.splitOn "\n").head?.getD ""
  !(trimStr first).startsWith "private "

def isRawByteContainer (signature : String) : Bool :=
  signature.contains "ByteArray"
    || signature.contains "Array UInt8"
    || signature.contains "List UInt8"

def approvedBodyBytesSig : String :=
  "def bodyBytes (request : UpstreamRequest) : ByteArray"

def approvedAuthSig : String :=
  "def authorizationHeaderValue (credential : Credential) : String"

def flaggedByteDecls (source : String) : List String :=
  (declarationBlocks source).filter (fun block =>
    let isPublic := isPublicBlock block
    let takes := containsIdent (paramsPortion block) "ValidatedRequest"
      || containsIdent (paramsPortion block) "ExchangePlan"
      || containsIdent (paramsPortion block) "UpstreamRequest"
    let returnsBytes := isRawByteContainer (returnPortion block)
    let approved := normalizeWs (headerBeforeAssign block) == approvedBodyBytesSig
    isPublic && takes && returnsBytes && !approved)

def flaggedCredentialDecls (source : String) : List String :=
  (declarationBlocks source).filter (fun block =>
    let isPublic := isPublicBlock block
    let takes := containsIdent (paramsPortion block) "Credential"
    let returnsStr := containsIdent (returnPortion block) "String"
    let approved := normalizeWs (headerBeforeAssign block) == approvedAuthSig
    let forwards := containsIdent block "authorizationHeaderValue"
    isPublic && takes && returnsStr && !approved && !forwards)

def affirmativeSource : String :=
  "import Llm\n\n" ++
  "def probe (r : Llm.Request.ValidatedRequest) (p : Llm.DeepSeek.ExchangePlan) (u : Llm.Request.UpstreamRequest) (ref : Llm.Deployment.CredentialRef) (c : Llm.DeepSeek.Credential) : String :=\n" ++
  "  (Llm.Request.summary r).requestedModel ++ Llm.DeepSeek.upstreamModel p ++\n" ++
  "  Llm.Deployment.credentialRefLabel ref ++ Llm.Request.method u ++ Llm.Request.origin u ++\n" ++
  "  Llm.Request.path u ++ Llm.DeepSeek.Credential.authorizationHeaderValue c\n\n" ++
  "def queryProbe (u : Llm.Request.UpstreamRequest) : Option String :=\n" ++
  "  Llm.Request.query u\n\n" ++
  "def reportProbe (u : Llm.Request.UpstreamRequest) : IO Unit := do\n" ++
  "  IO.println s!\"{Llm.Request.query u} {(Llm.Request.headers u).length} {(Llm.Request.bodyBytes u).size}\"\n"

structure NegativeProbe where
  name : String
  decl : String
  token : String

def negativeProbes : List NegativeProbe := [
  -- UpstreamRequest named extra extractors
  { name := "upstream_sealedBodyBytes",
    decl := "def probe (u : Llm.Request.UpstreamRequest) : ByteArray := Llm.Request.sealedBodyBytes u",
    token := "sealedBodyBytes" },
  { name := "upstream_rawBody",
    decl := "def probe (u : Llm.Request.UpstreamRequest) : ByteArray := Llm.Request.rawBody u",
    token := "rawBody" },
  { name := "upstream_upstreamBody",
    decl := "def probe (u : Llm.Request.UpstreamRequest) : ByteArray := Llm.Request.upstreamBody u",
    token := "upstreamBody" },
  { name := "upstream_unsealBody",
    decl := "def probe (u : Llm.Request.UpstreamRequest) : ByteArray := Llm.Request.unsealBody u",
    token := "unsealBody" },
  -- UpstreamRequest field/projection/printing/construction
  { name := "upstream_methodValue",
    decl := "def probe (u : Llm.Request.UpstreamRequest) : String := u.methodValue",
    token := "methodValue" },
  { name := "upstream_originValue",
    decl := "def probe (u : Llm.Request.UpstreamRequest) : String := u.originValue",
    token := "originValue" },
  { name := "upstream_pathValue",
    decl := "def probe (u : Llm.Request.UpstreamRequest) : String := u.pathValue",
    token := "pathValue" },
  { name := "upstream_queryValue",
    decl := "def probe (u : Llm.Request.UpstreamRequest) : Bool := u.queryValue == none",
    token := "queryValue" },
  { name := "upstream_headersValue",
    decl := "def probe (u : Llm.Request.UpstreamRequest) : Bool := u.headersValue.isEmpty",
    token := "headersValue" },
  { name := "upstream_bodyValue",
    decl := "def probe (u : Llm.Request.UpstreamRequest) : Bool := u.bodyValue.isEmpty",
    token := "bodyValue" },
  { name := "upstream_patternProjection",
    decl := "def probe (u : Llm.Request.UpstreamRequest) : Bool :=\n  let ⟨_, _, _, _, _, _⟩ := u\n  true",
    token := "not an inductive type" },
  { name := "upstream_repr",
    decl := "def probe (u : Llm.Request.UpstreamRequest) : String := repr u",
    token := "Repr" },
  { name := "upstream_toString",
    decl := "def probe (u : Llm.Request.UpstreamRequest) : String := toString u",
    token := "ToString" },
  { name := "upstream_construct",
    decl := "def probe : Llm.Request.UpstreamRequest :=\n  { methodValue := \"POST\", originValue := \"\", pathValue := \"/\", queryValue := none, headersValue := [], bodyValue := ByteArray.empty }",
    token := "structure" },
  { name := "upstream_casesOn",
    decl := "def probe (u : Llm.Request.UpstreamRequest) : Bool := Llm.Request.UpstreamRequest.casesOn u",
    token := "casesOn" },
  -- ExchangePlan and ValidatedRequest named byte extractors and field extractors
  { name := "plan_bodyBytes",
    decl := "def probe (p : Llm.DeepSeek.ExchangePlan) : ByteArray := Llm.Request.bodyBytes p",
    token := "bodyBytes" },
  { name := "validated_bodyBytes",
    decl := "def probe (r : Llm.Request.ValidatedRequest) : ByteArray := Llm.Request.bodyBytes r",
    token := "bodyBytes" },
  { name := "plan_sealedBodyBytes",
    decl := "def probe (p : Llm.DeepSeek.ExchangePlan) : ByteArray := Llm.Request.sealedBodyBytes p",
    token := "sealedBodyBytes" },
  { name := "validated_sealedBodyBytes",
    decl := "def probe (r : Llm.Request.ValidatedRequest) : ByteArray := Llm.Request.sealedBodyBytes r",
    token := "sealedBodyBytes" },
  { name := "plan_bodyValue",
    decl := "def probe (p : Llm.DeepSeek.ExchangePlan) : Bool := p.bodyValue.isEmpty",
    token := "bodyValue" },
  { name := "plan_requestValue",
    decl := "def probe (p : Llm.DeepSeek.ExchangePlan) : Bool := p.requestValue == p.requestValue",
    token := "requestValue" },
  { name := "plan_deploymentValue",
    decl := "def probe (p : Llm.DeepSeek.ExchangePlan) : Bool := p.deploymentValue.requestedModel == \"deepseek-chat\"",
    token := "deploymentValue" },
  { name := "validated_bodyValue",
    decl := "def probe (r : Llm.Request.ValidatedRequest) : Bool := r.bodyValue.isEmpty",
    token := "bodyValue" },
  { name := "validated_body",
    decl := "def probe (r : Llm.Request.ValidatedRequest) : Bool := r.body.isEmpty",
    token := "body" },
  { name := "plan_repr",
    decl := "def probe (p : Llm.DeepSeek.ExchangePlan) : String := repr p",
    token := "Repr" },
  { name := "plan_toString",
    decl := "def probe (p : Llm.DeepSeek.ExchangePlan) : String := toString p",
    token := "ToString" },
  { name := "validated_repr",
    decl := "def probe (r : Llm.Request.ValidatedRequest) : String := repr r",
    token := "Repr" },
  { name := "validated_toString",
    decl := "def probe (r : Llm.Request.ValidatedRequest) : String := toString r",
    token := "ToString" },
  { name := "plan_construct",
    decl := "def probe (r : Llm.Request.ValidatedRequest) (d : Llm.Deployment.Deployment) : Llm.DeepSeek.ExchangePlan :=\n  { requestValue := r, deploymentValue := d, upstreamModelValue := \"deepseek-chat\" }",
    token := "structure" },
  { name := "validated_construct",
    decl := "def probe (r : Llm.Request.ValidatedRequest) : Llm.Request.ValidatedRequest :=\n  { summaryValue := Llm.Request.summary r, bodyValue := ByteArray.empty }",
    token := "structure" },
  -- Credential field/secret projection/printing/construction
  { name := "credential_secretValue",
    decl := "def probe (c : Llm.DeepSeek.Credential) : Bool := c.secretValue == \"x\"",
    token := "secretValue" },
  { name := "credential_patternProjection",
    decl := "def probe (c : Llm.DeepSeek.Credential) : Bool :=\n  let ⟨_⟩ := c\n  true",
    token := "not an inductive type" },
  { name := "credential_repr",
    decl := "def probe (c : Llm.DeepSeek.Credential) : String := repr c",
    token := "Repr" },
  { name := "credential_toString",
    decl := "def probe (c : Llm.DeepSeek.Credential) : String := toString c",
    token := "ToString" },
  { name := "credential_construct",
    decl := "def probe : Llm.DeepSeek.Credential := { secretValue := \"x\" }",
    token := "structure" },
  { name := "credential_ns_secretValue",
    decl := "def probe (c : Llm.DeepSeek.Credential) : String := Llm.DeepSeek.Credential.secretValue c",
    token := "secretValue" },
  { name := "credential_rawSecret",
    decl := "def probe (c : Llm.DeepSeek.Credential) : String := Llm.DeepSeek.Credential.rawSecret c",
    token := "rawSecret" },
  { name := "credential_casesOn",
    decl := "def probe (c : Llm.DeepSeek.Credential) : Bool := Llm.DeepSeek.Credential.casesOn c",
    token := "casesOn" },
  -- CredentialRef field/projection/printing/construction
  { name := "credentialRef_labelValue",
    decl := "def probe (ref : Llm.Deployment.CredentialRef) : Bool := ref.labelValue == \"x\"",
    token := "labelValue" },
  { name := "credentialRef_patternProjection",
    decl := "def probe (ref : Llm.Deployment.CredentialRef) : Bool :=\n  let ⟨_⟩ := ref\n  true",
    token := "not an inductive type" },
  { name := "credentialRef_repr",
    decl := "def probe (ref : Llm.Deployment.CredentialRef) : String := repr ref",
    token := "Repr" },
  { name := "credentialRef_toString",
    decl := "def probe (ref : Llm.Deployment.CredentialRef) : String := toString ref",
    token := "ToString" },
  { name := "credentialRef_construct",
    decl := "def probe : Llm.Deployment.CredentialRef := { labelValue := \"x\" }",
    token := "structure" },
  { name := "credentialRef_casesOn",
    decl := "def probe (ref : Llm.Deployment.CredentialRef) : Bool := Llm.Deployment.CredentialRef.casesOn ref",
    token := "casesOn" }
]

def main : IO Unit := do
  let body := "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"
  let secret := "sk-synthetic-opaque-1"
  let refLabel := "env:DEEPSEEK_PROD_KEY"
  let id ← expectOk "deployment id" (DeploymentId.ofString "deploy-c5h")
  let origin ← expectOk "origin" (Origin.ofString "https://api.deepseek.com")
  let credentialRef ← expectOk "credential ref" (CredentialRef.ofString refLabel)
  let deployment : Deployment := {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "deepseek-chat"
    upstreamModel := none
    origin := origin
    apiVersion := none
    credentialRef := credentialRef
    usageRole := .owner
  }
  let registry ← expectOk "registry" (DeploymentRegistry.ofList [deployment])
  let input : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := body.toUTF8
    nativeHeaders := []
  }
  let request ← expectOk "admission" (Llm.Request.admit RequestLimits.default input)
  let plan ← expectOk "plan" (Llm.DeepSeek.plan registry request)
  let credential ← expectOk "credential" (Llm.DeepSeek.Credential.ofSecret secret)
  let upstream ← expectOk "build" (Llm.DeepSeek.buildUpstreamRequest plan credential)

  ensure ((Llm.Request.summary request).requestedModel == "deepseek-chat")
    s!"summary requested model: got {repr (Llm.Request.summary request).requestedModel}"
  ensure (Llm.DeepSeek.upstreamModel plan == "deepseek-chat")
    s!"plan upstream model: got {repr (Llm.DeepSeek.upstreamModel plan)}"
  ensure (Llm.Request.method upstream == "POST")
    s!"method: got {repr (Llm.Request.method upstream)}"
  ensure (Llm.Request.path upstream == "/chat/completions")
    s!"path: got {repr (Llm.Request.path upstream)}"
  ensure (Llm.Request.query upstream == none)
    s!"query: got {repr (Llm.Request.query upstream)}"
  ensure ((Llm.Request.headers upstream).length == 5)
    s!"header count: got {(Llm.Request.headers upstream).length}"
  ensure ((Llm.Request.bodyBytes upstream).size == body.toUTF8.size)
    s!"body byte size: got {(Llm.Request.bodyBytes upstream).size}"
  ensure (credentialRefLabel credentialRef == refLabel)
    s!"credential ref label: got {repr (credentialRefLabel credentialRef)}"
  ensure (Llm.DeepSeek.Credential.authorizationHeaderValue credential == "Bearer " ++ secret)
    s!"credential header value: got {repr (Llm.DeepSeek.Credential.authorizationHeaderValue credential)}"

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

    for probe in negativeProbes do
      let src := "import Llm\n\n" ++ probe.decl ++ "\n"
      let path ← writeProbe tmp probe.name src
      let out ← runLean tmp path
      let diag := out.stderr ++ out.stdout
      ensure (out.exitCode != 0)
        s!"negative probe {probe.name} compiled with exit 0\ndiagnostic:\n{diag}"
      ensure (containsSubstr diag probe.token)
        s!"negative probe {probe.name} diagnostic did not name {repr probe.token}\ndiagnostic:\n{diag}"
      ensure (!containsSubstr diag "unknown module" && !containsSubstr diag "Unknown module")
        s!"negative probe {probe.name} reported an unknown module\ndiagnostic:\n{diag}"
      for root in ["Unknown identifier `Llm.Request`", "Unknown identifier `Llm.DeepSeek`",
          "Unknown identifier `Llm.Deployment`", "Unknown identifier `Llm`"] do
        ensure (!containsSubstr diag root)
          s!"negative probe {probe.name} reported {root}\ndiagnostic:\n{diag}"

    let leakedBodySrc :=
      "def leakedBody (r : ValidatedRequest) : ByteArray := ByteArray.empty\n"
    let leakedBodyFlags := flaggedByteDecls leakedBodySrc
    ensure (leakedBodyFlags.any (fun block => containsIdent block "leakedBody"))
      s!"planted leakedBody control was not flagged: {repr leakedBodyFlags}"

    let leakedUpstreamSrc :=
      "def leakedUpstreamBody (u : UpstreamRequest) : Array UInt8 := #[]\n"
    let leakedUpstreamFlags := flaggedByteDecls leakedUpstreamSrc
    ensure (leakedUpstreamFlags.any (fun block => containsIdent block "leakedUpstreamBody"))
      s!"planted leakedUpstreamBody control was not flagged: {repr leakedUpstreamFlags}"

    let leakSecretSrc :=
      "def leakSecret (c : Credential) : String := \"\"\n"
    let leakSecretFlags := flaggedCredentialDecls leakSecretSrc
    ensure (leakSecretFlags.any (fun block => containsIdent block "leakSecret"))
      s!"planted leakSecret control was not flagged: {repr leakSecretFlags}"

    let approvedBodySrc :=
      "def bodyBytes (request : UpstreamRequest) : ByteArray := ByteArray.empty\n"
    ensure ((flaggedByteDecls approvedBodySrc).isEmpty)
      s!"planted approved bodyBytes control was flagged: {repr (flaggedByteDecls approvedBodySrc)}"

    let summaryProbeSrc :=
      "def summaryProbe (r : ValidatedRequest) : RequestSummary := summary r\n"
    ensure ((flaggedByteDecls summaryProbeSrc).isEmpty)
      s!"planted summaryProbe control was flagged by byte detector: {repr (flaggedByteDecls summaryProbeSrc)}"
    ensure ((flaggedCredentialDecls summaryProbeSrc).isEmpty)
      s!"planted summaryProbe control was flagged by credential detector: {repr (flaggedCredentialDecls summaryProbeSrc)}"

    let authProbeSrc :=
      "def authProbe (c : Credential) : String := Credential.authorizationHeaderValue c\n"
    ensure ((flaggedCredentialDecls authProbeSrc).isEmpty)
      s!"planted authProbe control was flagged: {repr (flaggedCredentialDecls authProbeSrc)}"
    ensure ((flaggedByteDecls authProbeSrc).isEmpty)
      s!"planted authProbe control was flagged by byte detector: {repr (flaggedByteDecls authProbeSrc)}"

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
      let byteFlags := flaggedByteDecls source
      ensure (byteFlags.isEmpty)
        s!"{path.toString}: public declaration takes sealed type and returns raw body bytes: {repr byteFlags}"
      let credentialFlags := flaggedCredentialDecls source
      ensure (credentialFlags.isEmpty)
        s!"{path.toString}: public declaration takes Credential and returns String: {repr credentialFlags}"
  finally
    IO.FS.removeDirAll tmp

  IO.println "C5h: PASS"
