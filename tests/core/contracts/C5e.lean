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

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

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
  "def probe (p : Llm.DeepSeek.ExchangePlan) (c : Llm.DeepSeek.Credential) : Except Llm.Error.Error Llm.DeepSeek.UpstreamRequest := Llm.DeepSeek.buildUpstreamRequest p c\n"

def fiveArgumentProbe : String :=
  "import Llm\n\n" ++
  "def probe (p : Llm.DeepSeek.ExchangePlan) (c : Llm.DeepSeek.Credential) : Except Llm.Error.Error Llm.DeepSeek.UpstreamRequest := Llm.DeepSeek.buildUpstreamRequest p c \"/evil\" (some \"x=1\") [(\"X-Evil\", \"1\")]\n"

def main : IO Unit := do
  let id ← expectOk "deployment id" (DeploymentId.ofString "deploy-c5e")
  let origin ← expectOk "origin" (Origin.ofString "https://api.deepseek.com")
  let credentialRef ← expectOk "credential ref"
    (CredentialRef.ofString "env:DEEPSEEK_PROD_KEY")
  let apiVersion := "2099-12-31"
  let deployment : Deployment := {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "deepseek-chat"
    upstreamModel := none
    origin := origin
    apiVersion := some apiVersion
    credentialRef := credentialRef
    usageRole := .owner
  }
  let registry ← expectOk "registry" (DeploymentRegistry.ofList [deployment])

  let validBody := "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"
  let validInput : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := validBody.toUTF8
    nativeHeaders := []
  }
  let request ← expectOk "admission" (Llm.Request.admit RequestLimits.default validInput)
  let plan ← expectOk "plan" (Llm.DeepSeek.plan registry request)
  let credential ← expectOk "credential"
    (Llm.DeepSeek.Credential.ofSecret "sk-synthetic-epsilon-5")
  let upstream ← expectOk "build"
    (Llm.DeepSeek.buildUpstreamRequest plan credential)

  let callerNativeHeaders : List (String × String) := [
    ("X-Caller", "injected"),
    ("Authorization", "Bearer sk-caller-forged")
  ]
  let callerInput : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := validBody.toUTF8
    nativeHeaders := callerNativeHeaders
  }
  let callerError ← expectRefusal "caller native headers"
    (Llm.Request.admit RequestLimits.default callerInput) .unsupportedHeader none

  let routingBody := "{\"model\":\"deepseek-chat\",\"messages\":[{}],\"host\":\"https://evil.invalid\"}"
  let routingInput : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := routingBody.toUTF8
    nativeHeaders := []
  }
  let routingError ← expectRefusal "routing override body"
    (Llm.Request.admit RequestLimits.default routingInput) .routingOverrideForbidden
    (some "host")

  ensure (Llm.Request.origin upstream == "https://api.deepseek.com")
    s!"origin: got {repr (Llm.Request.origin upstream)}"
  ensure (Llm.Request.path upstream == "/chat/completions")
    s!"path: got {repr (Llm.Request.path upstream)}"
  ensure (Llm.Request.query upstream == none)
    s!"query: got {repr (Llm.Request.query upstream)}"
  let headers := Llm.Request.headers upstream
  let headerNames := headers.map (fun (name, _) => name)
  ensure (headerNames == ["Host", "Authorization", "Content-Type", "Content-Length", "Accept"])
    s!"header names: got {repr headerNames}"

  let tokens := ["X-Caller", "injected", "sk-caller-forged", "X-Evil", "2099-12-31",
    "evil.invalid", "/v1", "?"]
  let surfaces : List String :=
    (headers.flatMap (fun (name, value) => [name, value]))
      ++ [Llm.Request.origin upstream, Llm.Request.path upstream]
      ++ (match Llm.Request.query upstream with
          | some query => [query]
          | none => [])
  for surface in surfaces do
    for token in tokens do
      ensure (!containsSubstr surface token)
        s!"token {repr token} leaked into upstream surface {repr surface}"

  let rawCaller := reprStr callerNativeHeaders
  ensure (containsSubstr rawCaller "X-Caller")
    "caller-header detector control failed on raw X-Caller"
  ensure (containsSubstr rawCaller "injected")
    "caller-header detector control failed on raw injected"
  ensure (containsSubstr rawCaller "sk-caller-forged")
    "caller-header detector control failed on raw sk-caller-forged"
  ensure (containsSubstr routingBody "evil.invalid")
    "routing-body detector control failed on raw evil.invalid"
  ensure (containsSubstr apiVersion "2099-12-31")
    "api-version detector control failed on raw version"
  ensure (containsSubstr fiveArgumentProbe "X-Evil")
    "probe detector control failed on raw X-Evil"

  let callerEnvelope := ErrorResponse.render (ErrorResponse.ofError callerError)
  let routingEnvelope := ErrorResponse.render (ErrorResponse.ofError routingError)
  for envelope in [callerEnvelope, routingEnvelope] do
    for token in ["X-Caller", "injected", "sk-caller-forged", "X-Evil", "2099-12-31",
        "evil.invalid", "/v1"] do
      ensure (!containsSubstr envelope token)
        s!"token {repr token} leaked into refusal envelope {repr envelope}"

  let repoRoot ← IO.currentDir
  let repoRootS := (← IO.FS.realPath repoRoot).toString
  let tmp0 ← IO.FS.createTempDir
  let tmp ← IO.FS.realPath tmp0
  let tmpS := tmp.toString
  try
    ensure (tmpS != repoRootS && !(tmpS.startsWith (repoRootS ++ "/")))
      s!"temporary directory {tmpS} is inside the repository {repoRootS}"

    let twoPath ← writeProbe tmp "build_two" twoArgumentProbe
    let twoOut ← runLean tmp twoPath
    ensure (twoOut.exitCode == 0)
      s!"two-argument build probe failed with exit {twoOut.exitCode}\nstdout:\n{twoOut.stdout}\nstderr:\n{twoOut.stderr}"

    let fivePath ← writeProbe tmp "build_five" fiveArgumentProbe
    let fiveOut ← runLean tmp fivePath
    let fiveDiag := fiveOut.stderr ++ fiveOut.stdout
    ensure (fiveOut.exitCode != 0)
      s!"five-argument build probe compiled with exit 0\ndiagnostic:\n{fiveDiag}"
    ensure (containsSubstr fiveDiag "Llm.DeepSeek.buildUpstreamRequest")
      s!"five-argument build probe diagnostic did not name Llm.DeepSeek.buildUpstreamRequest\ndiagnostic:\n{fiveDiag}"
    ensure (!containsSubstr fiveDiag "unknown module"
        && !containsSubstr fiveDiag "Unknown module")
      s!"five-argument build probe reported an unknown module\ndiagnostic:\n{fiveDiag}"
  finally
    IO.FS.removeDirAll tmp

  IO.println "C5e: PASS"
