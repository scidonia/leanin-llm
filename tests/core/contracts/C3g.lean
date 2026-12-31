import Llm

open Llm
open Llm.Error
open Llm.Limits
open Llm.Deployment
open Llm.Request

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def hasSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def admitBranch (branch : String) : String :=
  "import Llm\n\n" ++
  "def probe : Bool :=\n" ++
  "  match Llm.Request.admit Llm.Limits.RequestLimits.default\n" ++
  "      { provider := Llm.Deployment.ProviderId.deepSeek,\n" ++
  "        operation := .chatCompletions,\n" ++
  "        body := r#\"{\"model\":\"deepseek-chat\",\"messages\":[{}]}\"#.toUTF8 } with\n" ++
  "  | .ok r => " ++ branch ++ "\n" ++
  "  | .error _ => false\n"

def affirmativeSource : String :=
  "import Llm\n\n" ++
  "def probe (r : Llm.Request.ValidatedRequest) : Llm.Request.RequestSummary :=\n" ++
  "  Llm.Request.summary r\n"

def negativeProbes : List (String × String × String) := [
  ("bodyValue", admitBranch "r.bodyValue.isEmpty", "bodyValue"),
  ("body", admitBranch "r.body.isEmpty", "body"),
  ("summaryValue",
    admitBranch "r.summaryValue.provider == Llm.Deployment.ProviderId.deepSeek",
    "summaryValue"),
  ("patternProjection", admitBranch "(let ⟨_, _⟩ := r; true)", "not an inductive type"),
  ("repr", admitBranch "(repr r).length > 0", "Repr"),
  ("toString", admitBranch "(toString r).length > 0", "ToString"),
  ("construct",
    admitBranch
      "(let _c : Llm.Request.ValidatedRequest := { summaryValue := Llm.Request.summary r, bodyValue := ByteArray.empty }; true)",
    "structure"),
  ("bodyBytes", admitBranch "Llm.Request.bodyBytes r == 0", "Llm.Request.bodyBytes")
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

def main : IO Unit := do
  let body := "{\"model\":\"deepseek-chat\",\"messages\":[{}]}"
  let input : RequestInput :=
    { provider := ProviderId.deepSeek, operation := .chatCompletions,
      body := body.toUTF8, nativeHeaders := [] }
  let request ←
    match Request.admit RequestLimits.default input with
    | .error e =>
        throw <| IO.userError
          s!"admission failed: {e.code.wireName} param {repr e.param}"
    | .ok request => pure request
  let s := summary request
  ensure (s.requestedModel == "deepseek-chat")
    s!"summary requestedModel mismatch: got {repr s.requestedModel}"
  ensure (s.mode == Mode.finite)
    s!"summary mode mismatch: got {repr s.mode}"
  ensure (s.provider == ProviderId.deepSeek)
    s!"summary provider mismatch: got {repr s.provider}"
  ensure (s.operation == Operation.chatCompletions)
    s!"summary operation mismatch: got {repr s.operation}"
  ensure (s.bodyBytesCount == body.toUTF8.size)
    s!"summary bodyBytesCount mismatch: got {s.bodyBytesCount}, expected {body.toUTF8.size}"
  ensure (s.nativeHeaderCount == 0)
    s!"summary nativeHeaderCount mismatch: got {s.nativeHeaderCount}"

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

    for (name, source, token) in negativeProbes do
      let path ← writeProbe tmp name source
      let out ← runLean tmp path
      let diag := out.stderr ++ out.stdout
      ensure (out.exitCode != 0)
        s!"negative probe {name} compiled with exit 0\ndiagnostic:\n{diag}"
      ensure (hasSubstr diag token)
        s!"negative probe {name} diagnostic did not name '{token}'\nstdout:\n{out.stdout}\nstderr:\n{out.stderr}"
      ensure (!(hasSubstr diag "unknown module") && !(hasSubstr diag "Unknown module"))
        s!"negative probe {name} reported an unknown module\nstdout:\n{out.stdout}\nstderr:\n{out.stderr}"
      ensure (!(hasSubstr diag "Unknown identifier `Llm.Request`"))
        s!"negative probe {name} reported unknown identifier Llm.Request\nstdout:\n{out.stdout}\nstderr:\n{out.stderr}"
  finally
    IO.FS.removeDirAll tmp

  IO.println "C3g: PASS"
