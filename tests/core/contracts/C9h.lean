import Llm

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def trimStr (s : String) : String :=
  let dropF := fun (xs : List Char) => List.dropWhile Char.isWhitespace xs
  String.ofList (dropF (List.reverse (dropF (List.reverse s.toList))))

def nonEmptyLines (s : String) : List String :=
  (s.splitOn "\n").filter (fun l => !(trimStr l).isEmpty)

def lastNonEmptyLine (s : String) : Option String :=
  (nonEmptyLines s).getLast?

def shQuote (s : String) : String :=
  "'" ++ s.replace "'" "'\\''" ++ "'"

def pathOf (root : System.FilePath) (rel : String) : System.FilePath :=
  System.FilePath.mk (root.toString ++ "/" ++ rel)

structure Invocation where
  cwd : String
  args : List String
  deriving Repr

def parseLakeLog (content : String) : List Invocation :=
  let rec go : List String → List Invocation
    | [] => []
    | l :: rest =>
      let parts := l.splitOn "\t"
      if parts.head? == some "cwd" then
        match parts.drop 1 with
        | cwd :: _ =>
          match rest with
          | argsLine :: rest' =>
            let aParts := argsLine.splitOn "\t"
            if aParts.head? == some "args" then
              { cwd := cwd, args := aParts.drop 1 } :: go rest'
            else
              [{ cwd := "MALFORMED", args := [argsLine] }]
          | [] => [{ cwd := "MALFORMED", args := [l] }]
        | [] => [{ cwd := "MALFORMED", args := [l] }]
      else
        [{ cwd := "MALFORMED", args := [l] }]
  go (nonEmptyLines content)

def resolveRealBash (inheritedPath : String) : IO String := do
  let r ← IO.Process.output {
    cmd := "bash"
    args := #["-c", "command -v bash"]
    env := #[("PATH", some inheritedPath)]
    inheritEnv := false
  }
  ensure (r.exitCode == 0) s!"could not locate bash: {r.stderr}"
  let p := trimStr r.stdout
  ensure (p.startsWith "/") s!"resolved bash path is not absolute: '{p}'"
  pure p

def chmodExec (tmpS realBash inheritedPath : String) (files : List String) : IO Unit := do
  let cmd := "chmod 755 " ++ String.join (files.map (fun f => " " ++ shQuote f))
  let r ← IO.Process.output {
    cmd := realBash
    args := #["-c", cmd]
    env := #[
      ("PATH", some (tmpS ++ "/bin:" ++ inheritedPath)),
      ("LC_ALL", some "C")
    ]
    inheritEnv := false
  }
  ensure (r.exitCode == 0) s!"chmod failed: {r.stderr}"

def scriptOf (lines : List String) : String :=
  String.join (lines.map (fun l => l ++ "\n"))

def lakeDoubleScript : String := scriptOf [
  "#!@@REALBASH@@",
  "log=\"${C9_LAKE_LOG:?}\"",
  "cwd=\"$(pwd -P)\"",
  "printf 'cwd\\t%s\\n' \"$cwd\" >> \"$log\"",
  "{",
  "  printf 'args'",
  "  for a in \"$@\"; do",
  "    printf '\\t%s' \"$a\"",
  "  done",
  "  printf '\\n'",
  "} >> \"$log\"",
  "if [[ \"$#\" -eq 1 && \"$1\" == \"build\" ]]; then",
  "  exit 0",
  "fi",
  "exit 63"
]

def bashDoubleScript : String := scriptOf [
  "#!@@REALBASH@@",
  "target=\"$1\"",
  "if [[ -n \"$target\" && -e \"$target\" ]]; then",
  "  target=\"$(cd -- \"$(dirname -- \"$target\")\" && pwd -P)/$(basename -- \"$target\")\"",
  "fi",
  "if [[ \"$target\" == \"@@TMP@@/tests/gate/run.sh\" ]]; then",
  "  printf 'gate-reentry\\n' >> \"${C9_AREA_LOG:?}\"",
  "  exit 0",
  "fi",
  "case \"$target\" in",
  "  \"@@TMP@@\"/tests/*/run.sh)",
  "    area=\"$(basename -- \"$(dirname -- \"$target\")\")\"",
  "    printf '%s\\n' \"$area\" >> \"${C9_AREA_LOG:?}\"",
  "    ;;",
  "esac",
  "exec \"@@REALBASH@@\" \"$@\""
]

def areaScript (tmpS area : String) : String := scriptOf [
  "#!@@REALBASH@@",
  "mkdir -p " ++ shQuote (tmpS ++ "/markers"),
  "printf '%s' " ++ shQuote area ++ " > " ++ shQuote (tmpS ++ "/markers/" ++ area)
]

def repoRunAreas (repoRoot : System.FilePath) : IO (List String) := do
  let testsDir := pathOf repoRoot "tests"
  let entries ← System.FilePath.readDir testsDir
  let mut areas : List String := []
  for entry in entries.toList do
    let dir := pathOf testsDir entry.fileName
    if ← System.FilePath.isDir dir then
      if ← System.FilePath.pathExists (pathOf dir "run.sh") then
        areas := areas ++ [entry.fileName]
  pure areas

def noDuplicates : List String → Bool
  | [] => true
  | x :: rest => !(rest.contains x) && noDuplicates rest

def sameAreaSet (a b : List String) : Bool :=
  a.all (fun x => b.contains x) && b.all (fun x => a.contains x)

def shellGlobRunAreas (realBash repoRoot : String) : IO (List String) := do
  let r ← IO.Process.output {
    cmd := realBash
    args := #["-c", "shopt -s nullglob; printf '%s\\n' tests/*/run.sh"]
    cwd := some repoRoot
    env := #[("LC_ALL", some "C")]
    inheritEnv := false
  }
  ensure (r.exitCode == 0) s!"repository shell glob discovery failed: {r.stderr}"
  let lines := nonEmptyLines r.stdout
  let areas := lines.filterMap (fun line =>
    match line.splitOn "/" with
    | ["tests", area, "run.sh"] => some area
    | _ => none)
  ensure (areas.length == lines.length)
    s!"unexpected tests/*/run.sh glob paths: {repr lines}"
  pure areas

def main : IO Unit := do
  let repoRoot ← IO.currentDir
  let repoRootS := (← IO.FS.realPath repoRoot).toString
  let inheritedPath := (← IO.getEnv "PATH").getD "/usr/bin:/bin"
  let realBash ← resolveRealBash inheritedPath

  let repoAreas ← repoRunAreas repoRoot
  ensure (!repoAreas.isEmpty)
    "repository tests/*/run.sh discovery found no areas"
  ensure (noDuplicates repoAreas)
    s!"repository tests/*/run.sh areas contain duplicates: {repr repoAreas}"
  for baseline in ["core", "gate", "handoff"] do
    ensure (repoAreas.contains baseline)
      s!"repository tests/*/run.sh areas {repr repoAreas} are missing baseline area '{baseline}'"
  let globAreas ← shellGlobRunAreas realBash repoRootS
  ensure (sameAreaSet repoAreas globAreas)
    s!"repository tests/*/run.sh areas {repr repoAreas} do not match shell glob discovery {repr globAreas}"

  let tmp0 ← IO.FS.createTempDir
  let tmp ← IO.FS.realPath tmp0
  let tmpS := tmp.toString
  try
    ensure (tmpS != repoRootS && !(tmpS.startsWith (repoRootS ++ "/")))
      s!"temporary directory {tmpS} is inside the repository {repoRootS}"

    let gateSource ← IO.FS.readFile (pathOf (System.FilePath.mk repoRootS) "tests/gate/run.sh")
    IO.FS.createDirAll (pathOf tmp "tests/gate")
    IO.FS.createDirAll (pathOf tmp "tests/core")
    IO.FS.createDirAll (pathOf tmp "tests/extra")
    IO.FS.createDirAll (pathOf tmp "bin")
    IO.FS.createDirAll (pathOf tmp "markers")
    IO.FS.writeFile (pathOf tmp "tests/gate/run.sh") gateSource
    IO.FS.writeFile (pathOf tmp "tests/core/run.sh")
      ((areaScript tmpS "core").replace "@@REALBASH@@" realBash)
    IO.FS.writeFile (pathOf tmp "tests/extra/run.sh")
      ((areaScript tmpS "extra").replace "@@REALBASH@@" realBash)
    IO.FS.writeFile (pathOf tmp "bin/lake")
      (lakeDoubleScript.replace "@@REALBASH@@" realBash)
    IO.FS.writeFile (pathOf tmp "bin/bash")
      ((bashDoubleScript.replace "@@TMP@@" tmpS).replace "@@REALBASH@@" realBash)
    chmodExec tmpS realBash inheritedPath
      [tmpS ++ "/bin/lake", tmpS ++ "/bin/bash",
       tmpS ++ "/tests/core/run.sh", tmpS ++ "/tests/extra/run.sh"]

    let env : Array (String × Option String) := #[
      ("PATH", some (tmpS ++ "/bin:" ++ inheritedPath)),
      ("LC_ALL", some "C"),
      ("C9_LAKE_LOG", some (tmpS ++ "/lake.log")),
      ("C9_AREA_LOG", some (tmpS ++ "/areas.log"))
    ]
    let res ← IO.Process.output {
      cmd := realBash
      args := #["tests/gate/run.sh"]
      cwd := some tmp
      env := env
      inheritEnv := false
    }
    ensure (res.exitCode == 0)
      s!"gate exited {res.exitCode}\nstdout:\n{res.stdout}\nstderr:\n{res.stderr}"
    match lastNonEmptyLine res.stdout with
    | some line =>
      ensure (line == "PASS gate")
        s!"expected last non-empty stdout line 'PASS gate', got '{line}'"
    | none => throw <| IO.userError "gate produced no non-empty stdout line"

    let logPath := pathOf tmp "lake.log"
    ensure (← System.FilePath.pathExists logPath) "lake log was not written"
    let invs := parseLakeLog (← IO.FS.readFile logPath)
    ensure (invs.length == 1)
      s!"expected exactly one lake invocation, saw {invs.length}: {repr invs}"
    match invs with
    | [inv] =>
      ensure (inv.args == ["build"])
        s!"expected lake build invocation, got args {repr inv.args}"
      ensure (inv.cwd == tmpS)
        s!"expected lake build working directory '{tmpS}', got '{inv.cwd}'"
    | _ => throw <| IO.userError "unexpected lake invocation list"

    for area in ["core", "extra"] do
      let marker := pathOf tmp ("markers/" ++ area)
      ensure (← System.FilePath.pathExists marker)
        s!"marker file for area '{area}' was not produced"
      let content ← IO.FS.readFile marker
      ensure (trimStr content == area)
        s!"marker file for area '{area}' contained '{content}'"

    let areasPath := pathOf tmp "areas.log"
    ensure (← System.FilePath.pathExists areasPath) "area log was not written"
    let areas := nonEmptyLines (← IO.FS.readFile areasPath)
    ensure (areas.length == 2 && areas.contains "core" && areas.contains "extra")
      s!"expected area log core and extra once each, got {repr areas}"
    ensure (!areas.contains "gate" && !areas.contains "gate-reentry")
      s!"gate recursed into itself: {repr areas}"
    for text in [res.stdout, res.stderr] do
      ensure (!containsSubstr text "FAIL") s!"output contains FAIL:\n{text}"
      ensure (!containsSubstr text "failing area") s!"output contains failing area:\n{text}"

  finally
    IO.FS.removeDirAll tmp
