import Llm

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def endsWithSub (hay needle : String) : Bool :=
  let h := hay.toList
  let n := needle.toList
  h.length >= n.length && h.drop (h.length - n.length) == n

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

def collectMap {α β : Type} (f : α → Option β) : List α → List β
  | [] => []
  | x :: xs =>
    match f x with
    | some y => y :: collectMap f xs
    | none => collectMap f xs

def runPath? (inv : Invocation) : Option String :=
  match inv.args with
  | a0 :: a1 :: a2 :: a3 :: [] =>
    if a0 == "env" && a1 == "lean" && a2 == "--run" then some a3 else none
  | _ => none

def compilePath? (inv : Invocation) : Option String :=
  match inv.args with
  | a0 :: a1 :: a2 :: [] =>
    if a0 == "env" && a1 == "lean" then some a2 else none
  | _ => none

def strLt (a b : String) : Bool :=
  let rec go : List Char → List Char → Bool
    | [], [] => false
    | [], _ :: _ => true
    | _ :: _, [] => false
    | x :: xs, y :: ys =>
        if x.toNat < y.toNat then true
        else if x.toNat > y.toNat then false
        else go xs ys
  go a.toList b.toList

def sortStrings (xs : List String) : List String :=
  let rec insert (x : String) : List String → List String
    | [] => [x]
    | y :: ys => if strLt x y then x :: y :: ys else y :: insert x ys
  xs.foldl (fun acc x => insert x acc) []

def exactSet (label : String) (actual expected : List String) : IO Unit := do
  ensure (!expected.isEmpty) s!"{label}: expected name list is empty"
  ensure (actual.length == expected.length)
    s!"{label}: expected {expected.length} entries, found {actual.length}: {repr actual}"
  for name in expected do
    ensure (actual.contains name) s!"{label}: missing entry {name}"
  for name in actual do
    ensure (expected.contains name) s!"{label}: unexpected entry {name}"

def listNames (dir : System.FilePath) : IO (List String) := do
  let entries ← System.FilePath.readDir dir
  pure (entries.toList.map (fun entry => entry.fileName))

partial def copyTree (src dst : System.FilePath) : IO Unit := do
  IO.FS.createDirAll dst
  let entries ← System.FilePath.readDir src
  for entry in entries.toList do
    let s := pathOf src entry.fileName
    let d := pathOf dst entry.fileName
    if ← System.FilePath.isDir s then
      copyTree s d
    else
      let content ← IO.FS.readFile s
      IO.FS.writeFile d content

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
  "  case \"$path\" in",
  "    \"@@TMP@@\"/tests/core/scenarios/*.lean|\"@@TMP@@\"/tests/core/contracts/*.lean)",
  "      if [[ ! -f \"$path\" ]]; then exit 64; fi",
  "      exit 0",
  "      ;;",
  "    \"@@TMP@@\"/tests/core/opaque/positive-control.lean)",
  "      if [[ ! -f \"$path\" ]]; then exit 64; fi",
  "      printf 'opaque-ok\\n'",
  "      exit 0",
  "      ;;",
  "    *)",
  "      exit 63",
  "      ;;",
  "  esac",
  "fi",
  "if [[ \"$#\" -eq 3 && \"$1\" == \"env\" && \"$2\" == \"lean\" ]]; then",
  "  probe=\"$3\"",
  "  case \"$probe\" in",
  "    \"@@TMP@@\"/tests/core/opaque/negative/*.lean)",
  "      if [[ ! -f \"$probe\" ]]; then exit 64; fi",
  "      token=\"$(sed -n 's/^-- *expect: *//p' \"$probe\" | head -n 1)\"",
  "      printf '%s: expected failure for %s\\n' \"$probe\" \"$token\" >&2",
  "      exit 1",
  "      ;;",
  "    *)",
  "      exit 63",
  "      ;;",
  "  esac",
  "fi",
  "exit 63"
]

def expectToken (content : String) : Option String :=
  let rec first : List String → Option String
    | [] => none
    | l :: rest =>
        let t := trimStr l
        if t.startsWith "--" then
          match t.splitOn "expect:" with
          | _ :: tokenPart :: _ =>
              let token := trimStr tokenPart
              if token.isEmpty then first rest else some token
          | _ => first rest
        else first rest
  first (content.splitOn "\n")

def expectedContractNames : List String :=
  ["c1.contract.md", "c2.contract.md", "c3.contract.md", "c4.contract.md",
   "c5.contract.md", "c6.contract.md", "c7.contract.md", "c8.contract.md",
   "c9.contract.md", "c10.contract.md", "c11.contract.md", "c12.contract.md",
   "c13.contract.md", "c14.contract.md", "c15.contract.md", "c16.contract.md",
   "c17.contract.md", "c18.contract.md", "c19.contract.md", "c20.contract.md"]
  ++ ["C1", "C2"].flatMap (fun p =>
      "abcde".toList.map (fun c => p ++ String.ofList [c] ++ ".lean"))
  ++ ["C3"].flatMap (fun p =>
      "abcdefg".toList.map (fun c => p ++ String.ofList [c] ++ ".lean"))
  ++ ["C4", "C5"].flatMap (fun p =>
      "abcdefghi".toList.map (fun c => p ++ String.ofList [c] ++ ".lean"))
  ++ ["C6", "C7"].flatMap (fun p =>
      "abcdefghijk".toList.map (fun c => p ++ String.ofList [c] ++ ".lean"))
  ++ ["C8"].flatMap (fun p =>
      "abcdef".toList.map (fun c => p ++ String.ofList [c] ++ ".lean"))
  ++ ["C9"].flatMap (fun p =>
      "abcdefghi".toList.map (fun c => p ++ String.ofList [c] ++ ".lean"))
  ++ ["C10a.lean", "C11a.lean", "C12a.lean", "C12b.lean", "C13a.lean",
      "C14a.lean", "C14b.lean", "C15a.lean", "C16a.lean",
      "C16b.lean", "C16c.lean", "C16d.lean", "C17a.lean", "C17b.lean",
      "C18a.lean", "C18b.lean", "C18c.lean", "C19a.lean", "C19b.lean",
      "C20a.lean", "C20b.lean", "C20c.lean"]

def expectedScenarioNames : List String := [
  "json_check.lean",
  "admission_check.lean",
  "plan_check.lean",
  "upstream_check.lean",
  "sse_check.lean",
  "pricing_check.lean",
  "lifecycle_check.lean",
  "fixture_check.lean",
  "provider_wire_check.lean",
  "openai_chat_check.lean",
  "openai_stream_check.lean",
  "openai_responses_stream_check.lean",
  "anthropic_messages_check.lean"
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

    copyTree (pathOf (System.FilePath.mk repoRootS) "tests/core") (pathOf tmp "tests/core")
    IO.FS.createDirAll (pathOf tmp "bin")
    IO.FS.writeFile (pathOf tmp "bin/lake")
      ((lakeDoubleScript.replace "@@TMP@@" tmpS).replace "@@REALBASH@@" realBash)
    chmodExec tmpS realBash inheritedPath [tmpS ++ "/bin/lake"]

    let scenarioNames ← listNames (pathOf tmp "tests/core/scenarios")
    exactSet "scenarios" scenarioNames expectedScenarioNames
    let contractNames ← listNames (pathOf tmp "tests/core/contracts")
    exactSet "contracts" contractNames expectedContractNames

    let sortedScenarios := sortStrings scenarioNames
    let sortedContracts := sortStrings contractNames
    let sortedContractLean := sortedContracts.filter (fun n => endsWithSub n ".lean")

    for name in scenarioNames do
      let content ← IO.FS.readFile (pathOf tmp ("tests/core/scenarios/" ++ name))
      ensure (!(trimStr content).isEmpty)
        s!"copied scenario check is empty: {name}"
    for name in contractNames do
      let content ← IO.FS.readFile (pathOf tmp ("tests/core/contracts/" ++ name))
      ensure (!(trimStr content).isEmpty)
        s!"copied contract check is empty: {name}"

    let opaqueDir := pathOf tmp "tests/core/opaque"
    ensure (← System.FilePath.pathExists (pathOf opaqueDir "positive-control.lean"))
      "copied opaque positive control is missing"
    let positiveContent ← IO.FS.readFile (pathOf opaqueDir "positive-control.lean")
    ensure (!(trimStr positiveContent).isEmpty)
      "copied opaque positive control is empty"
    ensure (← System.FilePath.isDir (pathOf opaqueDir "negative"))
      "copied opaque negative directory is missing"
    let negativeNames ← listNames (pathOf opaqueDir "negative")
    let negativeLeanRaw := negativeNames.filter (fun n => endsWithSub n ".lean")
    ensure (!negativeLeanRaw.isEmpty) "copied opaque negative directory has no .lean probes"
    let negativeLean := sortStrings negativeLeanRaw
    for surface in ["validated_", "plan_", "upstream_", "credential_", "credential_ref_"] do
      ensure (negativeLean.any (fun n => n.startsWith surface))
        s!"copied opaque negative probes lack a {surface} surface probe"
    for name in negativeLean do
      let content ← IO.FS.readFile (pathOf opaqueDir ("negative/" ++ name))
      ensure (!(trimStr content).isEmpty)
        s!"copied opaque negative probe is empty: {name}"
      ensure ((expectToken content).isSome)
        s!"copied opaque negative probe lacks an -- expect: token: {name}"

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
    ensure (res.exitCode == 0)
      s!"core runner exited {res.exitCode}\nstdout:\n{res.stdout}\nstderr:\n{res.stderr}"
    match lastNonEmptyLine res.stdout with
    | some line =>
      ensure (line == "PASS core")
        s!"expected last non-empty stdout line 'PASS core', got '{line}'"
    | none => throw <| IO.userError "core runner produced no non-empty stdout line"
    ensure (!containsSubstr res.stderr "FAIL")
      s!"core runner stderr contains FAIL:\n{res.stderr}"

    let logPath := pathOf tmp "lake.log"
    ensure (← System.FilePath.pathExists logPath) "lake log was not written"
    let invs := parseLakeLog (← IO.FS.readFile logPath)
    ensure (!invs.isEmpty) "lake log records no invocation"
    for inv in invs do
      ensure (inv.cwd == tmpS)
        s!"lake invocation working directory {inv.cwd}, expected {tmpS}"
    match invs with
    | first :: _ =>
      ensure (first.args == ["build"])
        s!"first lake invocation is not build: {repr first.args}"
    | [] => throw <| IO.userError "lake log records no invocation"
    let buildInvs := invs.filter (fun inv => inv.args == ["build"])
    ensure (buildInvs.length == 1)
      s!"expected exactly one lake build invocation, saw {buildInvs.length}"

    let runPaths := collectMap runPath? invs
    let scenarioPaths := sortedScenarios.map (fun n =>
      tmpS ++ "/tests/core/scenarios/" ++ n)
    let contractPaths := sortedContractLean.map (fun n =>
      tmpS ++ "/tests/core/contracts/" ++ n)
    let positivePath := tmpS ++ "/tests/core/opaque/positive-control.lean"
    let expectedRunPaths := scenarioPaths ++ contractPaths ++ [positivePath]
    ensure (runPaths == expectedRunPaths)
      s!"lake env lean --run sequence mismatch:\nactual: {repr runPaths}\nexpected: {repr expectedRunPaths}"

    let compilePaths := collectMap compilePath? invs
    let negativePaths := negativeLean.map (fun n =>
      tmpS ++ "/tests/core/opaque/negative/" ++ n)
    ensure (sortStrings compilePaths == negativePaths)
      s!"negative probe compilations mismatch:\nactual: {repr (sortStrings compilePaths)}\nexpected: {repr negativePaths}"
    ensure (compilePaths.length == negativePaths.length)
      s!"expected {negativePaths.length} negative probe compilations, saw {compilePaths.length}"
    ensure (invs.length == 1 + runPaths.length + compilePaths.length)
      s!"lake log contains unexpected invocations: {repr invs}"

  finally
    IO.FS.removeDirAll tmp
