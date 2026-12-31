import Lean

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def trimStr (s : String) : String :=
  let dropF := fun (xs : List Char) => List.dropWhile Char.isWhitespace xs
  String.ofList (dropF (List.reverse (dropF (List.reverse s.toList))))

def nonEmptyLines (s : String) : List String :=
  (s.splitOn "\n").filter (fun l => !(trimStr l).isEmpty)

def lastNonEmptyLine (s : String) : Option String :=
  (nonEmptyLines s).getLast?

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

def listSetEq (xs ys : List String) : Bool :=
  xs.all (fun x => ys.contains x) && ys.all (fun y => xs.contains y)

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

def bashDoubleScript : String := scriptOf [
  "#!@@REALBASH@@",
  "target=\"$1\"",
  "if [[ -n \"$target\" && -e \"$target\" ]]; then",
  "  target=\"$(cd -- \"$(dirname -- \"$target\")\" && pwd -P)/$(basename -- \"$target\")\"",
  "fi",
  "if [[ \"$target\" == \"@@TMP@@/tests/gate/run.sh\" ]]; then",
  "  printf 'gate-reentry\\n' >> \"${C1_AREA_LOG:?}\"",
  "  exit 0",
  "fi",
  "case \"$target\" in",
  "  \"@@TMP@@\"/tests/*/run.sh)",
  "    area=\"$(basename -- \"$(dirname -- \"$target\")\")\"",
  "    printf '%s\\n' \"$area\" >> \"${C1_AREA_LOG:?}\"",
  "    ;;",
  "esac",
  "exec \"@@REALBASH@@\" \"$@\""
]

def areaScript (area : String) (exitCode : Nat) : String := scriptOf [
  "#!@@REALBASH@@",
  "mkdir -p \"$C1_MARKER_DIR\"",
  "printf '%s' '" ++ area ++ "' > \"$C1_MARKER_DIR/" ++ area ++ "\"",
  s!"exit {exitCode}"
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

def checkMarker (tmpS area : String) : IO Unit := do
  let m := pathOf tmpS ("markers/" ++ area)
  ensure (← System.FilePath.pathExists m) s!"marker file for area '{area}' was not produced"
  let content ← IO.FS.readFile m
  ensure (trimStr content == area) s!"marker file for area '{area}' contained '{content}'"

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
    let gateSrc ← IO.FS.readFile (pathOf repoRootS "tests/gate/run.sh")
    IO.FS.createDirAll (pathOf tmpS "tests/gate")
    IO.FS.createDirAll (pathOf tmpS "tests/alpha")
    IO.FS.createDirAll (pathOf tmpS "tests/beta")
    IO.FS.createDirAll (pathOf tmpS "bin")
    IO.FS.createDirAll (pathOf tmpS "markers")
    IO.FS.writeFile (pathOf tmpS "tests/gate/run.sh") gateSrc
    IO.FS.writeFile (pathOf tmpS "tests/alpha/run.sh") (areaScript "alpha" 0)
    IO.FS.writeFile (pathOf tmpS "tests/beta/run.sh") (areaScript "beta" 0)
    IO.FS.writeFile (pathOf tmpS "bin/lake")
      (lakeDoubleScript.replace "@@REALBASH@@" realBash)
    IO.FS.writeFile (pathOf tmpS "bin/bash")
      ((bashDoubleScript.replace "@@TMP@@" tmpS).replace "@@REALBASH@@" realBash)
    chmodExec tmpS realBash inheritedPath
      [tmpS ++ "/bin/lake", tmpS ++ "/bin/bash"]
    let env : Array (String × Option String) := #[
      ("PATH", some (tmpS ++ "/bin:" ++ inheritedPath)),
      ("LC_ALL", some "C"),
      ("C1_LAKE_LOG", some (tmpS ++ "/lake.log")),
      ("C1_AREA_LOG", some (tmpS ++ "/areas.log")),
      ("C1_MARKER_DIR", some (tmpS ++ "/markers"))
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
    | none =>
      throw <| IO.userError s!"gate produced no non-empty stdout line"
    let invs := parseLakeLog (← readOptional (pathOf tmpS "lake.log"))
    ensure (invs.length == 1)
      s!"expected exactly one lake invocation, saw {invs.length}"
    match invs with
    | [inv] =>
      ensure (inv.args == ["build"])
        s!"expected lake build invocation, got args {repr inv.args}"
      ensure (inv.cwd == tmpS)
        s!"expected lake build working directory '{tmpS}', got '{inv.cwd}'"
    | _ => throw <| IO.userError "unexpected lake invocation list"
    checkMarker tmpS "alpha"
    checkMarker tmpS "beta"
    let areas := nonEmptyLines (← readOptional (pathOf tmpS "areas.log"))
    ensure (areas.length == 2)
      s!"expected exactly two area invocations, saw {repr areas}"
    ensure (areas.contains "alpha" && areas.contains "beta")
      s!"expected area log to contain alpha and beta, got {repr areas}"
    ensure (!areas.contains "gate" && !areas.contains "gate-reentry")
      s!"gate was invoked recursively: {repr areas}"
  finally
    IO.FS.removeDirAll tmp
