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
  "if [[ \"$#\" -eq 4 && \"$1\" == \"env\" && \"$2\" == \"lean\" && \"$3\" == \"--run\" ]]; then",
  "  path=\"$4\"",
  "  base=\"$(basename -- \"$path\")\"",
  "  if [[ \"$base\" == *fail* ]]; then",
  "    exit 1",
  "  fi",
  "  exit 0",
  "fi",
  "exit 63"
]

def main : IO Unit := do
  let repoRootS := (← IO.FS.realPath (← IO.currentDir)).toString
  let tmp0 ← IO.FS.createTempDir
  let tmp ← IO.FS.realPath tmp0
  let tmpS := tmp.toString
  try
    ensure (tmpS != repoRootS && !(tmpS.startsWith (repoRootS ++ "/")))
      s!"temporary directory {tmpS} is inside the repository {repoRootS}"
    let inheritedPath := (← IO.getEnv "PATH").getD "/usr/bin:/bin"
    let realBash ← resolveRealBash inheritedPath

    let runScript ← IO.FS.readFile (pathOf (System.FilePath.mk repoRootS) "tests/core/run.sh")
    IO.FS.createDirAll (pathOf tmp "tests/core/scenarios")
    IO.FS.createDirAll (pathOf tmp "tests/core/contracts")
    IO.FS.createDirAll (pathOf tmp "bin")
    IO.FS.writeFile (pathOf tmp "tests/core/run.sh") runScript
    IO.FS.writeFile (pathOf tmp "tests/core/scenarios/alpha_pass.lean") "-- stub\n"
    IO.FS.writeFile (pathOf tmp "tests/core/contracts/beta_fail.lean") "-- stub\n"
    IO.FS.writeFile (pathOf tmp "tests/core/contracts/zeta_after.lean") "-- stub\n"
    IO.FS.writeFile (pathOf tmp "bin/lake")
      (lakeDoubleScript.replace "@@REALBASH@@" realBash)
    chmodExec tmpS realBash inheritedPath [tmpS ++ "/bin/lake"]

    let env : Array (String × Option String) := #[
      ("PATH", some (tmpS ++ "/bin:" ++ inheritedPath)),
      ("LC_ALL", some "C"),
      ("C9_LAKE_LOG", some (tmpS ++ "/lake.log"))
    ]
    let res ← IO.Process.output {
      cmd := realBash
      args := #["tests/core/run.sh"]
      cwd := some tmp
      env := env
      inheritEnv := false
    }
    ensure (res.exitCode == 1)
      s!"core runner exited {res.exitCode}, expected 1\nstdout:\n{res.stdout}\nstderr:\n{res.stderr}"
    let expectedLine := "FAIL core: " ++ tmpS ++ "/tests/core/contracts/beta_fail.lean"
    let stderrLines := res.stderr.splitOn "\n"
    ensure (stderrLines.contains expectedLine)
      s!"stderr missing exact line '{expectedLine}':\n{res.stderr}"
    ensure (!containsSubstr res.stdout "PASS core")
      s!"stdout contains PASS core on failure:\n{res.stdout}"

    let logPath := pathOf tmp "lake.log"
    ensure (← System.FilePath.pathExists logPath) "lake log was not written"
    let invs := parseLakeLog (← IO.FS.readFile logPath)
    let alphaPath := tmpS ++ "/tests/core/scenarios/alpha_pass.lean"
    let betaPath := tmpS ++ "/tests/core/contracts/beta_fail.lean"
    let expectedArgs : List (List String) := [
      ["build"],
      ["env", "lean", "--run", alphaPath],
      ["env", "lean", "--run", betaPath]
    ]
    ensure (invs.map (fun inv => inv.args) == expectedArgs)
      s!"unexpected lake invocation sequence: {repr (invs.map (fun inv => inv.args))}"
    for inv in invs do
      ensure (inv.cwd == tmpS)
        s!"lake invocation working directory {inv.cwd}, expected {tmpS}"
    for inv in invs do
      for arg in inv.args do
        ensure (!containsSubstr arg "zeta_after.lean")
          s!"runner invoked zeta_after.lean after failing check: {repr inv.args}"

  finally
    IO.FS.removeDirAll tmp
