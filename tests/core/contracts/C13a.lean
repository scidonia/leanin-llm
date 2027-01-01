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

def containsTypeMismatch (text : String) : Bool :=
  containsSubstr text "Type mismatch" || containsSubstr text "type mismatch"

def trimStr (s : String) : String :=
  let dropF := fun (xs : List Char) => List.dropWhile Char.isWhitespace xs
  String.ofList (dropF (List.reverse (dropF (List.reverse s.toList))))

def expectMarker? (source : String) : Option String :=
  let markerPrefix := "-- expect:"
  let rec go (lines : List String) : Option String :=
    match lines with
    | [] => none
    | line :: rest =>
        let trimmed := trimStr line
        if trimmed.startsWith markerPrefix then
          some (trimStr (String.ofList
            (trimmed.toList.drop markerPrefix.toList.length)))
        else go rest
  go (source.splitOn "\n")

def ensureCleanDiagnostic (label diag : String) : IO Unit := do
  ensure (!containsSubstr diag "unknown module" && !containsSubstr diag "Unknown module")
    s!"{label} reported an unknown module\ndiagnostic:\n{diag}"
  for root in ["Unknown identifier `Llm.Request`", "Unknown identifier `Llm.DeepSeek`",
      "Unknown identifier `Llm.Deployment`", "Unknown identifier `Llm`"] do
    ensure (!containsSubstr diag root)
      s!"{label} reported {root}\ndiagnostic:\n{diag}"

def canonicalHeaders (body secret : String) : List (String × String) := [
  ("Host", "api.deepseek.com"),
  ("Authorization", "Bearer " ++ secret),
  ("Content-Type", "application/json"),
  ("Content-Length", toString body.toUTF8.size),
  ("Accept", "application/json")
]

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

def runLeanRun (dir : System.FilePath) (path : System.FilePath) : IO IO.Process.Output :=
  IO.Process.output {
    cmd := "lean"
    args := #["--run", path.toString]
    cwd := some dir
    inheritEnv := true
  }

def arbitraryPathProbe : String :=
  r#"import Llm

def probe (p : Llm.DeepSeek.ExchangePlan) :
    Except Llm.Error.Error Llm.DeepSeek.UpstreamRequest :=
  Llm.Request.assembleUpstream p "/evil" none []
"#

def unapprovedHeaderProbe : String :=
  r#"import Llm

def probe (p : Llm.DeepSeek.ExchangePlan) :
    Except Llm.Error.Error Llm.DeepSeek.UpstreamRequest :=
  Llm.Request.assembleUpstream p "/chat/completions" none [("X-Evil", "1")]
"#

def affirmativeProbe : String :=
  r#"import Llm

def probe (p : Llm.DeepSeek.ExchangePlan) (c : Llm.DeepSeek.Credential) :
    Except Llm.Error.Error Llm.DeepSeek.UpstreamRequest :=
  Llm.DeepSeek.buildUpstreamRequest p c
"#

def childSource : String :=
  r#"import Llm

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

def expectRefusal {α : Type} (name : String) (res : Except Error α)
    (code : ErrorCode) (param : Option String) : IO Unit := do
  match res with
  | .ok _ =>
      throw <| IO.userError
        s!"{name}: expected {code.wireName} param {repr param}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected code {code.wireName}, got {e.code.wireName}"
      ensure (e.param == param)
        s!"{name}: expected param {repr param}, got {repr e.param}"

def main : IO Unit := do
  let body := "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"
  let id ← expectOk "deployment id" (DeploymentId.ofString "deploy-c13a-child")
  let origin ← expectOk "origin" (Origin.ofString "https://api.deepseek.com")
  let credentialRef ← expectOk "credential ref"
    (CredentialRef.ofString "env:DEEPSEEK_PROD_KEY")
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

  expectRefusal "missing bearer"
    (Llm.Request.buildPreparedUpstream plan "Basic sk-synthetic-r5-1")
    .invalidCredential none
  expectRefusal "bearer with space"
    (Llm.Request.buildPreparedUpstream plan "Bearer has space")
    .invalidCredential none
  let oversized := "Bearer " ++ String.ofList (List.replicate 8193 'a')
  expectRefusal "oversized authorization"
    (Llm.Request.buildPreparedUpstream plan oversized)
    .invalidHeaderValue (some "Authorization")

  let prepared ← expectOk "valid bearer"
    (Llm.Request.buildPreparedUpstream plan "Bearer sk-synthetic-r5-1")
  ensure (Llm.Request.method prepared == "POST") "prepared method"
  ensure (Llm.Request.origin prepared == "https://api.deepseek.com") "prepared origin"
  ensure (Llm.Request.path prepared == "/chat/completions") "prepared path"
  ensure (Llm.Request.query prepared == none) "prepared query"
  let expectedHeaders : List (String × String) := [
    ("Host", "api.deepseek.com"),
    ("Authorization", "Bearer sk-synthetic-r5-1"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString body.toUTF8.size),
    ("Accept", "application/json")
  ]
  ensure (Llm.Request.headers prepared == expectedHeaders)
    s!"prepared headers: got {repr (Llm.Request.headers prepared)}"
  ensure (Llm.Request.bodyBytes prepared == body.toUTF8)
    "prepared body bytes differ from admitted bytes"
  IO.println "C13a child: PASS"
"#

def main : IO Unit := do
  let body := "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"
  let id ← expectOk "deployment id" (DeploymentId.ofString "deploy-c13a")
  let origin ← expectOk "origin" (Origin.ofString "https://api.deepseek.com")
  let credentialRef ← expectOk "credential ref"
    (CredentialRef.ofString "env:DEEPSEEK_PROD_KEY")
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

  let credA ← expectOk "credential A"
    (Llm.DeepSeek.Credential.ofSecret "sk-synthetic-r5-1")
  let credB ← expectOk "credential B"
    (Llm.DeepSeek.Credential.ofSecret "sk-synthetic-r5-2")
  let builtA1 ← expectOk "build A1" (Llm.DeepSeek.buildUpstreamRequest plan credA)
  let builtB ← expectOk "build B" (Llm.DeepSeek.buildUpstreamRequest plan credB)
  let builtA2 ← expectOk "build A2" (Llm.DeepSeek.buildUpstreamRequest plan credA)
  for (label, upstream, secret) in
      [("first A", builtA1, "sk-synthetic-r5-1"),
       ("B", builtB, "sk-synthetic-r5-2"),
       ("second A", builtA2, "sk-synthetic-r5-1")] do
    ensure (Llm.Request.method upstream == "POST")
      s!"{label} method: got {repr (Llm.Request.method upstream)}"
    ensure (Llm.Request.origin upstream == "https://api.deepseek.com")
      s!"{label} origin: got {repr (Llm.Request.origin upstream)}"
    ensure (Llm.Request.path upstream == "/chat/completions")
      s!"{label} path: got {repr (Llm.Request.path upstream)}"
    ensure (Llm.Request.query upstream == none)
      s!"{label} query: got {repr (Llm.Request.query upstream)}"
    ensure (Llm.Request.headers upstream == canonicalHeaders body secret)
      s!"{label} headers: got {repr (Llm.Request.headers upstream)}, expected {repr (canonicalHeaders body secret)}"
    ensure (Llm.Request.bodyBytes upstream == body.toUTF8)
      s!"{label} body bytes differ from admitted bytes"
  ensure (Llm.Request.headers builtA1 == Llm.Request.headers builtA2)
    "repeated same-credential builds returned different headers"
  ensure (Llm.Request.headers builtB != Llm.Request.headers builtA1)
    "different-credential builds returned identical headers"
  ensure (Llm.DeepSeek.requestedModel plan == "deepseek-chat")
    s!"plan requested model: got {repr (Llm.DeepSeek.requestedModel plan)}"
  ensure (Llm.DeepSeek.upstreamModel plan == "deepseek-chat")
    s!"plan upstream model: got {repr (Llm.DeepSeek.upstreamModel plan)}"
  ensure (Llm.DeepSeek.mode plan == .finite)
    s!"plan mode: got {repr (Llm.DeepSeek.mode plan)}"
  ensure (Llm.DeepSeek.bodyBytesCount plan == body.toUTF8.size)
    s!"plan body byte count: got {Llm.DeepSeek.bodyBytesCount plan}"
  ensure (Origin.render (Llm.DeepSeek.origin plan) == "https://api.deepseek.com")
    s!"plan origin: got {repr (Origin.render (Llm.DeepSeek.origin plan))}"
  ensure (Llm.DeepSeek.apiVersion plan == none)
    s!"plan api version: got {repr (Llm.DeepSeek.apiVersion plan)}"

  let _ ← expectOk "generic assembly still succeeds"
    (Llm.Request.assembleUpstream plan "/custom/path" (some "a=1") [("X-Custom", "value")])

  let repoRoot ← IO.currentDir
  let repoRootS := (← IO.FS.realPath repoRoot).toString
  let tmp0 ← IO.FS.createTempDir
  let tmp ← IO.FS.realPath tmp0
  let tmpS := tmp.toString
  try
    ensure (tmpS != repoRootS && !(tmpS.startsWith (repoRootS ++ "/")))
      s!"temporary directory {tmpS} is inside the repository {repoRootS}"

    let arbitraryPath ← writeProbe tmp "external_arbitrary_path" arbitraryPathProbe
    let arbitraryOut ← runLean tmp arbitraryPath
    let arbitraryDiag := arbitraryOut.stderr ++ arbitraryOut.stdout
    ensure (arbitraryOut.exitCode != 0)
      s!"external arbitrary-path probe compiled with exit 0\ndiagnostic:\n{arbitraryDiag}"
    ensure (containsSubstr arbitraryDiag "GenericUpstreamRequest")
      s!"external arbitrary-path probe diagnostic did not name GenericUpstreamRequest\ndiagnostic:\n{arbitraryDiag}"
    ensure (containsTypeMismatch arbitraryDiag)
      s!"external arbitrary-path probe diagnostic did not report a type mismatch\ndiagnostic:\n{arbitraryDiag}"
    ensureCleanDiagnostic "external arbitrary-path probe" arbitraryDiag

    let unapprovedHeader ← writeProbe tmp "external_unapproved_header" unapprovedHeaderProbe
    let headerOut ← runLean tmp unapprovedHeader
    let headerDiag := headerOut.stderr ++ headerOut.stdout
    ensure (headerOut.exitCode != 0)
      s!"external unapproved-header probe compiled with exit 0\ndiagnostic:\n{headerDiag}"
    ensure (containsSubstr headerDiag "GenericUpstreamRequest")
      s!"external unapproved-header probe diagnostic did not name GenericUpstreamRequest\ndiagnostic:\n{headerDiag}"
    ensure (containsTypeMismatch headerDiag)
      s!"external unapproved-header probe diagnostic did not report a type mismatch\ndiagnostic:\n{headerDiag}"
    ensureCleanDiagnostic "external unapproved-header probe" headerDiag

    let affirmativePath ← writeProbe tmp "external_affirmative" affirmativeProbe
    let affirmativeOut ← runLean tmp affirmativePath
    ensure (affirmativeOut.exitCode == 0)
      s!"affirmative control probe failed with exit {affirmativeOut.exitCode}\nstdout:\n{affirmativeOut.stdout}\nstderr:\n{affirmativeOut.stderr}"

    for (name, trackedPath) in [
        ("upstream_arbitrary_path", "tests/core/opaque/negative/upstream_arbitrary_path.lean"),
        ("upstream_unapproved_header", "tests/core/opaque/negative/upstream_unapproved_header.lean")] do
      ensure (← System.FilePath.pathExists trackedPath)
        s!"tracked probe {trackedPath} is missing"
      let source ← IO.FS.readFile trackedPath
      let marker := expectMarker? source
      ensure (marker == some "GenericUpstreamRequest")
        s!"tracked probe {trackedPath} first expect marker: got {repr marker}"
      let copyPath ← writeProbe tmp ("tracked_" ++ name) source
      let trackedOut ← runLean tmp copyPath
      let trackedDiag := trackedOut.stderr ++ trackedOut.stdout
      ensure (trackedOut.exitCode != 0)
        s!"tracked probe {trackedPath} compiled with exit 0\ndiagnostic:\n{trackedDiag}"
      ensure (containsSubstr trackedDiag "GenericUpstreamRequest")
        s!"tracked probe {trackedPath} diagnostic did not name GenericUpstreamRequest\ndiagnostic:\n{trackedDiag}"
      ensureCleanDiagnostic s!"tracked probe {trackedPath}" trackedDiag

    let childPath ← writeProbe tmp "prepared_policy_child" childSource
    let childOut ← runLeanRun tmp childPath
    ensure (childOut.exitCode == 0)
      s!"prepared-policy child failed with exit {childOut.exitCode}\nstdout:\n{childOut.stdout}\nstderr:\n{childOut.stderr}"
    ensure (containsSubstr childOut.stdout "C13a child: PASS")
      s!"prepared-policy child did not print its pass marker\nstdout:\n{childOut.stdout}\nstderr:\n{childOut.stderr}"
  finally
    IO.FS.removeDirAll tmp

  IO.println "C13a: PASS"
