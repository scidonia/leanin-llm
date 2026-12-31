import Lean

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def trimStr (s : String) : String :=
  let dropF := fun (xs : List Char) => List.dropWhile Char.isWhitespace xs
  String.ofList (dropF (List.reverse (dropF (List.reverse s.toList))))

def nonEmptyLines (s : String) : List String :=
  (s.splitOn "\n").filter (fun l => !(trimStr l).isEmpty)

def shQuote (s : String) : String :=
  "'" ++ s.replace "'" "'\\''" ++ "'"

def pathOf (root rel : String) : System.FilePath :=
  System.FilePath.mk (root ++ "/" ++ rel)

def readOptional (path : System.FilePath) : IO String := do
  if ← System.FilePath.pathExists path then
    IO.FS.readFile path
  else
    pure ""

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

def runPath? (inv : Invocation) : Option String :=
  match inv.args with
  | a0 :: a1 :: a2 :: a3 :: [] =>
    if a0 == "env" && a1 == "lean" && a2 == "--run" then some a3 else none
  | _ => none

def scriptOf (lines : List String) : String :=
  String.join (lines.map (fun l => l ++ "\n"))

def lakeDoubleScript : String := scriptOf [
  "#!@@REALBASH@@",
  "log=\"${C1_LAKE_LOG:?}\"",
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
  "  if [[ ! -e \"$path\" ]]; then",
  "    exit 64",
  "  fi",
  "  base=\"$(basename -- \"$path\")\"",
  "  if [[ \"$base\" == *fail* ]]; then",
  "    exit 1",
  "  fi",
  "  exit 0",
  "fi",
  "exit 63"
]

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

def main : IO Unit := do
  let repoRoot ← IO.currentDir
  let repoRootS := (← IO.FS.realPath repoRoot).toString
  let tmp0 ← IO.FS.createTempDir
  let tmp ← IO.FS.realPath tmp0
  let tmpS := tmp.toString
  try
    ensure (tmpS != repoRootS && !(tmpS.startsWith (repoRootS ++ "/")))
      s!"temporary directory {tmpS} is inside the repository {repoRootS}"
    let inheritedPath := (← IO.getEnv "PATH").getD "/usr/bin:/bin"
    let realBash ← resolveRealBash inheritedPath
    let coreSrc ← IO.FS.readFile (pathOf repoRootS "tests/core/run.sh")
    IO.FS.createDirAll (pathOf tmpS "tests/core/scenarios")
    IO.FS.createDirAll (pathOf tmpS "tests/core/contracts")
    IO.FS.createDirAll (pathOf tmpS "bin")
    IO.FS.writeFile (pathOf tmpS "tests/core/run.sh") coreSrc
    IO.FS.writeFile (pathOf tmpS "tests/core/scenarios/alpha_pass.lean") "-- check\n"
    IO.FS.writeFile (pathOf tmpS "tests/core/contracts/beta_fail.lean") "-- check\n"
    IO.FS.writeFile (pathOf tmpS "tests/core/contracts/zeta_after.lean") "-- check\n"
    IO.FS.writeFile (pathOf tmpS "bin/lake")
      (lakeDoubleScript.replace "@@REALBASH@@" realBash)
    chmodExec tmpS realBash inheritedPath [tmpS ++ "/bin/lake"]
    let env : Array (String × Option String) := #[
      ("PATH", some (tmpS ++ "/bin:" ++ inheritedPath)),
      ("LC_ALL", some "C"),
      ("C1_LAKE_LOG", some (tmpS ++ "/lake.log"))
    ]
    let alphaCanon := (← IO.FS.realPath (pathOf tmpS "tests/core/scenarios/alpha_pass.lean")).toString
    let betaCanon := (← IO.FS.realPath (pathOf tmpS "tests/core/contracts/beta_fail.lean")).toString
    let res ← IO.Process.output {
      cmd := realBash
      args := #["tests/core/run.sh"]
      cwd := some tmp
      env := env
      inheritEnv := false
    }
    ensure (res.exitCode == 1)
      s!"expected core runner exit status 1, got {res.exitCode}\nstdout:\n{res.stdout}\nstderr:\n{res.stderr}"
    ensure (nonEmptyLines res.stderr |>.contains ("FAIL core: " ++ betaCanon))
      s!"expected stderr line 'FAIL core: {betaCanon}', got:\n{res.stderr}"
    ensure (!(res.stdout.contains "PASS core"))
      s!"stdout unexpectedly contained 'PASS core':\n{res.stdout}"
    let invs := parseLakeLog (← readOptional (pathOf tmpS "lake.log"))
    ensure (invs.length == 3)
      s!"expected one build and two check invocations before the failure, saw {invs.length}"
    match invs with
    | buildInv :: r1 :: r2 :: [] =>
      ensure (buildInv.args == ["build"])
        s!"expected lake build invocation, got args {repr buildInv.args}"
      ensure (buildInv.cwd == tmpS)
        s!"expected lake build working directory '{tmpS}', got '{buildInv.cwd}'"
      ensure (runPath? r1 == some alphaCanon)
        s!"expected first check '{alphaCanon}', got args {repr r1.args}"
      ensure (runPath? r2 == some betaCanon)
        s!"expected failing check '{betaCanon}', got args {repr r2.args}"
    | _ => throw <| IO.userError "unexpected lake invocation list"
    let zetaSeen := invs.any (fun inv => inv.args.any (fun a => a.contains "zeta_after.lean"))
    ensure (!zetaSeen)
      s!"check zeta_after.lean ran after the failing check"
  finally
    IO.FS.removeDirAll tmp
