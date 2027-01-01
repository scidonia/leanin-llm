import Llm

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def countOccurrences (hay needle : String) : Nat :=
  if needle.isEmpty then 0 else (hay.splitOn needle).length - 1

def trimStr (s : String) : String :=
  let dropF := (fun (xs : List Char) => List.dropWhile Char.isWhitespace xs)
  String.ofList (dropF (List.reverse (dropF (List.reverse s.toList))))

def nonEmptyLines (s : String) : List String :=
  (s.splitOn "\n").filter (fun l => !(trimStr l).isEmpty)

def lastNonEmptyLine (s : String) : Option String :=
  (nonEmptyLines s).getLast?

def listNames (dir : System.FilePath) : IO (List String) := do
  let entries ← System.FilePath.readDir dir
  pure (entries.toList.map (fun entry => entry.fileName))

def pathOf (root : System.FilePath) (rel : String) : System.FilePath :=
  System.FilePath.mk (root.toString ++ "/" ++ rel)

def exactSet (label : String) (actual expected : List String) : IO Unit := do
  ensure (!expected.isEmpty) s!"{label}: expected name list is empty"
  ensure (actual.length == expected.length)
    s!"{label}: expected {expected.length} entries, found {actual.length}: {repr actual}"
  for name in expected do
    ensure (actual.contains name) s!"{label}: missing entry {name}"
  for name in actual do
    ensure (expected.contains name) s!"{label}: unexpected entry {name}"

def expectedRequestNames : List String := [
  "text_stream.json",
  "finite_stream_false.json",
  "finite_stream_omitted.json",
  "unknown_inert_extensions.json",
  "escaped_duplicate_key.json",
  "duplicate_nested_key.json",
  "non_object_root.json",
  "routing_override.json",
  "privileged_mode.json",
  "trailing_whitespace.json",
  "utf8_extension.json"
]

def expectedResponseNames : List String := [
  "text_done.sse",
  "tool_call_deltas.sse",
  "reasoning.sse",
  "trailing_usage.sse",
  "usage_cache_reasoning.sse",
  "missing_usage_clean.sse",
  "usage_zeros.sse",
  "repeated_usage.sse",
  "truncated_no_done.sse",
  "provider_error.sse",
  "malformed_event.sse",
  "split_utf8.sse",
  "split_cr.sse",
  "split_lf.sse",
  "split_crlf.sse",
  "comments.sse",
  "multi_data.sse",
  "empty_records.sse"
]

def main : IO Unit := do
  let repoRoot ← IO.currentDir
  let fixtureDir := pathOf repoRoot "tests/fixtures"
  let requestNames ← listNames (pathOf fixtureDir "requests")
  let responseNames ← listNames (pathOf fixtureDir "responses")
  exactSet "requests" requestNames expectedRequestNames
  exactSet "responses" responseNames expectedResponseNames

  let checkPath := pathOf repoRoot "tests/core/scenarios/fixture_check.lean"
  let checkContent ← IO.FS.readFile checkPath
  ensure (!(trimStr checkContent).isEmpty) "fixture_check.lean is empty"

  for name in expectedRequestNames ++ expectedResponseNames do
    ensure (containsSubstr checkContent name)
      s!"fixture_check.lean does not reference fixture file {name}"
  for needle in [
      "Llm.Request.admit",
      "Llm.DeepSeek.plan",
      "Llm.DeepSeek.buildUpstreamRequest",
      "Llm.DeepSeek.observeStart",
      "Llm.DeepSeek.observeChunk",
      "Llm.DeepSeek.observeEnd",
      "Llm.DeepSeek.classifyCleanEnd",
      "IO.userError"] do
    ensure (containsSubstr checkContent needle)
      s!"fixture_check.lean does not exercise {needle}"
  ensure (containsSubstr checkContent "tests")
    "fixture_check.lean does not reference the tests fixture path"
  ensure (containsSubstr checkContent "fixtures")
    "fixture_check.lean does not reference the fixtures path"
  ensure (countOccurrences checkContent "fixture_check: PASS" == 1)
    s!"fixture_check.lean must contain the exact literal fixture_check: PASS exactly once, found {(countOccurrences checkContent "fixture_check: PASS")}"
  ensure (trimStr checkContent |>.endsWith "IO.println \"fixture_check: PASS\"")
    "fixture_check.lean does not print fixture_check: PASS only at the end"

  let res ← IO.Process.output {
    cmd := "lean"
    args := #["--run", "tests/core/scenarios/fixture_check.lean"]
  }
  ensure (res.exitCode == 0)
    s!"fixture_check.lean exited {res.exitCode}\nstdout:\n{res.stdout}\nstderr:\n{res.stderr}"
  match lastNonEmptyLine res.stdout with
  | some line =>
    ensure (line == "fixture_check: PASS")
      s!"expected last non-empty stdout line 'fixture_check: PASS', got '{line}'"
  | none => throw <| IO.userError "fixture_check.lean produced no non-empty stdout line"

  IO.println "C9i: PASS"
