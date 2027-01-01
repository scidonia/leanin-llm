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

def makeDeployment (idText : String) (requestedModel : String)
    (upstreamModel : Option String) : IO Deployment := do
  let id ← requireDeploymentId idText
  let origin ← requireOrigin "https://api.deepseek.com"
  let credentialRef ← requireCredentialRef "env:DEEPSEEK_PROD_KEY"
  pure {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := requestedModel
    upstreamModel := upstreamModel
    origin := origin
    apiVersion := none
    credentialRef := credentialRef
    usageRole := .owner
  }

def bodyFor (model : String) : String :=
  "{\"model\":\"" ++ model ++ "\",\"messages\":[{}]}"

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
      throw <| IO.userError
        s!"admission of {repr body}: expected ok, got {e.code.wireName} param {repr e.param}"

def expectRefusal {α : Type} (name : String) (res : Except Error α)
    (code : ErrorCode) (param : Option String := none) : IO Error := do
  match res with
  | .ok _ =>
      throw <| IO.userError
        s!"{name}: expected {code.wireName} param {repr param}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected code {code.wireName}, got {e.code.wireName}"
      ensure (e.param == param)
        s!"{name}: expected param {repr param}, got {repr e.param}"
      pure e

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

def twoArgumentProbe : String :=
  "import Llm\n\n" ++
  "def probe (registry : Llm.Deployment.DeploymentRegistry) (request : Llm.Request.ValidatedRequest) : Except Llm.Error.Error Llm.DeepSeek.ExchangePlan := Llm.DeepSeek.plan registry request\n"

def threeArgumentProbe : String :=
  "import Llm\n\n" ++
  "def probe (registry : Llm.Deployment.DeploymentRegistry) (request : Llm.Request.ValidatedRequest) (credential : Llm.DeepSeek.Credential) : Except Llm.Error.Error Llm.DeepSeek.ExchangePlan := Llm.DeepSeek.plan registry request credential\n"

def main : IO Unit := do
  let secret := "sk-synthetic-secret-9c4"
  let present ← makeDeployment "present" "model-present" none
  let differ ← makeDeployment "differ" "model-requested" (some "model-upstream")
  let registry ←
    match DeploymentRegistry.ofList [present, differ] with
    | .ok registry => pure registry
    | .error e =>
        throw <| IO.userError
          s!"registry: expected ok, got {e.code.wireName} param {repr e.param}"

  let credential ←
    match Llm.DeepSeek.Credential.ofSecret secret with
    | .ok credential => pure credential
    | .error e =>
        throw <| IO.userError
          s!"credential fixture: rejected as {e.code.wireName} param {repr e.param}"
  let headerValue := Llm.DeepSeek.Credential.authorizationHeaderValue credential
  ensure (headerValue == "Bearer " ++ secret)
    s!"authorization header value: got {repr headerValue}, expected {repr ("Bearer " ++ secret)}"
  ensure (hasSubstr secret secret)
    "secret detector affirmative control on raw secret is false"
  ensure (hasSubstr headerValue secret)
    "secret detector affirmative control on authorization header value is false"

  let presentRequest ← admitBody (bodyFor "model-present")
  let presentPlan ←
    match Llm.DeepSeek.plan registry presentRequest with
    | .ok plan => pure plan
    | .error e =>
        throw <| IO.userError
          s!"present-model plan: expected ok, got {e.code.wireName} param {repr e.param}"

  let surfaces : List (String × String) := [
    ("summary representation", reprStr (Llm.DeepSeek.summary presentPlan)),
    ("requested model", Llm.DeepSeek.requestedModel presentPlan),
    ("upstream model", Llm.DeepSeek.upstreamModel presentPlan),
    ("rendered origin", Origin.render (Llm.DeepSeek.origin presentPlan)),
    ("rendered api version", reprStr (Llm.DeepSeek.apiVersion presentPlan)),
    ("credential reference label",
      credentialRefLabel (Llm.DeepSeek.credentialRef presentPlan)),
    ("usage role representation", reprStr (Llm.DeepSeek.usageRole presentPlan))
  ]
  for (name, surface) in surfaces do
    ensure (!(hasSubstr surface secret))
      s!"plan surface {name} contains the secret: {repr surface}"

  let missingRequest ← admitBody (bodyFor "model-missing")
  let missingError ← expectRefusal "missing-model plan"
    (Llm.DeepSeek.plan registry missingRequest) .deploymentNotFound none
  let missingBody := ErrorResponse.render (ErrorResponse.ofError missingError)
  ensure (!(hasSubstr missingBody secret))
    s!"missing-model refusal body contains the secret: {repr missingBody}"

  let differRequest ← admitBody (bodyFor "model-requested")
  let differError ← expectRefusal "differing-model plan"
    (Llm.DeepSeek.plan registry differRequest) .modelRewriteUnsupported none
  let differBody := ErrorResponse.render (ErrorResponse.ofError differError)
  ensure (!(hasSubstr differBody secret))
    s!"differing-model refusal body contains the secret: {repr differBody}"

  let repoRoot ← IO.currentDir
  let repoRootS := (← IO.FS.realPath repoRoot).toString
  let tmp0 ← IO.FS.createTempDir
  let tmp ← IO.FS.realPath tmp0
  let tmpS := tmp.toString
  try
    ensure (tmpS != repoRootS && !(tmpS.startsWith (repoRootS ++ "/")))
      s!"temporary directory {tmpS} is inside the repository {repoRootS}"

    let twoPath ← writeProbe tmp "plan_two" twoArgumentProbe
    let twoOut ← runLean tmp twoPath
    ensure (twoOut.exitCode == 0)
      s!"two-argument plan probe failed with exit {twoOut.exitCode}\nstdout:\n{twoOut.stdout}\nstderr:\n{twoOut.stderr}"

    let threePath ← writeProbe tmp "plan_three" threeArgumentProbe
    let threeOut ← runLean tmp threePath
    let threeDiag := threeOut.stderr ++ threeOut.stdout
    ensure (threeOut.exitCode != 0)
      s!"three-argument plan probe compiled with exit 0\ndiagnostic:\n{threeDiag}"
    ensure (hasSubstr threeDiag "Llm.DeepSeek.plan")
      s!"three-argument plan probe diagnostic did not name Llm.DeepSeek.plan\nstdout:\n{threeOut.stdout}\nstderr:\n{threeOut.stderr}"
    ensure (!(hasSubstr threeDiag "unknown module") && !(hasSubstr threeDiag "Unknown module"))
      s!"three-argument plan probe reported an unknown module\nstdout:\n{threeOut.stdout}\nstderr:\n{threeOut.stderr}"
  finally
    IO.FS.removeDirAll tmp

  IO.println "C4i: PASS"
