import Llm

open Llm
open Llm.Limits
open Llm.Usage
open Llm.DeepSeek
open Llm.DeepSeek.Sse

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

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

def probeSrc (body : String) : String :=
  "import Llm\n\n" ++ body

def hasRootReport (diag : String) : Bool :=
  let d := diag.toLower
  containsSubstr d "unknown module" ||
  containsSubstr diag "Unknown identifier `Llm`" ||
  containsSubstr diag "Unknown identifier `Llm.DeepSeek`" ||
  containsSubstr diag "Unknown identifier `Llm.DeepSeek.Sse`" ||
  containsSubstr d "unknown identifier `llm`" ||
  containsSubstr d "unknown identifier `llm.deepseek`" ||
  containsSubstr d "unknown identifier `llm.deepseek.sse`"

def affirmativeProbe : String := probeSrc
  ("def probe (l : Llm.Limits.StreamLimits) (s : Llm.DeepSeek.Sse.SseState) (o : Llm.DeepSeek.ObserveState) (chunk : ByteArray) : Nat :=\n" ++
   "  let (s', _) := Llm.DeepSeek.Sse.foldChunk l (Llm.DeepSeek.Sse.finish s) 0 chunk (fun a _ => a + 1)\n" ++
   "  let snap := Llm.DeepSeek.Sse.snapshot s'\n" ++
   "  let os := Llm.DeepSeek.observeEnd (Llm.DeepSeek.observeChunk l o chunk)\n" ++
   "  snap.observedBytes + snap.eventCount + (match snap.breach with | none => 0 | some _ => 1) + (if snap.pendingEventAtEnd then 1 else 0) + os.eventCount + os.observedBytes\n\n" ++
   "def probeObserve (os : Llm.DeepSeek.ObserveSnapshot) : Bool :=\n" ++
   "  (match os.usage.availability with | .unknown => true | _ => false) &&\n" ++
   "  (match os.observedModel with | none => true | some _ => false) &&\n" ++
   "  (match os.finishReason with | none => true | some _ => false) &&\n" ++
   "  os.done && (os.invalidEventCount == 0) && !os.pendingEventAtEnd\n")

def negativeProbes : List (String × String × String) := [
  ("sse_field_pendingLine", "pendingLine",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) : List UInt8 := s.pendingLine\n"),
  ("sse_field_pendingData", "pendingData",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) : List String := s.pendingData\n"),
  ("sse_field_pendingBytes", "pendingBytes",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) : Nat := s.pendingBytes\n"),
  ("sse_field_pendingCR", "pendingCR",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) : Bool := s.pendingCR\n"),
  ("sse_field_observedBytes", "observedBytes",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) : Nat := s.observedBytes\n"),
  ("sse_field_eventCount", "eventCount",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) : Nat := s.eventCount\n"),
  ("sse_field_breach", "breach",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) : Option Llm.Limits.LimitBreach := s.breach\n"),
  ("sse_field_pendingEventAtEnd", "pendingEventAtEnd",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) : Bool := s.pendingEventAtEnd\n"),
  ("observe_field_sse", "sse",
    probeSrc "def probe (o : Llm.DeepSeek.ObserveState) : Nat := (o.sse).observedBytes\n"),
  ("observe_field_facts", "facts",
    probeSrc "def probe (o : Llm.DeepSeek.ObserveState) : Nat := o.facts\n"),
  ("observe_field_pendingLine", "pendingLine",
    probeSrc "def probe (o : Llm.DeepSeek.ObserveState) : List UInt8 := o.pendingLine\n"),
  ("observe_field_pendingData", "pendingData",
    probeSrc "def probe (o : Llm.DeepSeek.ObserveState) : List String := o.pendingData\n"),
  ("observe_field_pendingBytes", "pendingBytes",
    probeSrc "def probe (o : Llm.DeepSeek.ObserveState) : Nat := o.pendingBytes\n"),
  ("extractor_sse_pendingLine", "pendingLine",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) : List UInt8 := Llm.DeepSeek.Sse.SseState.pendingLine s\n"),
  ("extractor_sse_pendingBytes", "pendingBytes",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) : Nat := Llm.DeepSeek.Sse.SseState.pendingBytes s\n"),
  ("extractor_observe_facts", "facts",
    probeSrc "def probe (o : Llm.DeepSeek.ObserveState) : Nat := Llm.DeepSeek.ObserveState.facts o\n"),
  ("constructor_sse_mk", "SseState.mk",
    probeSrc "def probe : Llm.DeepSeek.Sse.SseState := Llm.DeepSeek.Sse.SseState.mk [] [] 0 false 0 0 none false\n"),
  ("constructor_observe_mk", "ObserveState.mk",
    probeSrc "def probe : Llm.DeepSeek.ObserveState := Llm.DeepSeek.ObserveState.mk\n"),
  ("pattern_sse", "not an inductive type",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) : Nat :=\n  let ⟨_, _, _, _, _, _, _, _⟩ := s\n  0\n"),
  ("pattern_observe", "not an inductive type",
    probeSrc "def probe (o : Llm.DeepSeek.ObserveState) : Nat :=\n  let ⟨_, _⟩ := o\n  0\n"),
  ("print_repr_sse", "Repr",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) : String := repr s\n"),
  ("print_tostring_sse", "ToString",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) : String := toString s\n"),
  ("print_repr_observe", "Repr",
    probeSrc "def probe (o : Llm.DeepSeek.ObserveState) : String := repr o\n"),
  ("print_tostring_observe", "ToString",
    probeSrc "def probe (o : Llm.DeepSeek.ObserveState) : String := toString o\n"),
  ("structure_literal_sse", "structure",
    probeSrc "def probe : Llm.DeepSeek.Sse.SseState :=\n  { pendingLine := [], pendingData := [], pendingBytes := 0, pendingCR := false,\n    observedBytes := 0, eventCount := 0, breach := none, pendingEventAtEnd := false }\n"),
  ("structure_literal_observe", "structure",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) : Llm.DeepSeek.ObserveState :=\n  { sse := s, facts := [] }\n"),
  ("casesOn_sse", "casesOn",
    probeSrc "def probe (s : Llm.DeepSeek.Sse.SseState) := Llm.DeepSeek.Sse.SseState.casesOn s\n"),
  ("casesOn_observe", "casesOn",
    probeSrc "def probe (o : Llm.DeepSeek.ObserveState) := Llm.DeepSeek.ObserveState.casesOn o\n")
]

def trimStr (s : String) : String :=
  let dropF := fun (xs : List Char) => List.dropWhile Char.isWhitespace xs
  String.ofList (dropF (List.reverse (dropF (List.reverse s.toList))))

def stripBlockComments (s : String) : String :=
  let rec go (cs : List Char) (depth : Nat) (acc : List Char) : List Char :=
    match cs with
    | [] => acc.reverse
    | '/' :: '-' :: rest =>
        if depth == 0 then go rest 1 acc else go rest (depth + 1) acc
    | '-' :: '/' :: rest =>
        if depth == 0 then go rest 0 acc else go rest (depth - 1) acc
    | c :: rest =>
        if depth == 0 then go rest 0 (c :: acc) else go rest depth acc
  String.ofList (go s.toList 0 [])

def stripLineComments (s : String) : String :=
  String.intercalate "\n" ((s.splitOn "\n").map (fun line =>
    match line.splitOn "--" with
    | before :: _ => before
    | [] => line))

partial def stripAttributes (s : String) : String :=
  let t := trimStr s
  if t.startsWith "@[" then
    match t.splitOn "]" with
    | _ :: rest => stripAttributes (String.intercalate "]" rest)
    | [] => t
  else
    t

def takeName (s : String) : String :=
  let rec go (cs : List Char) (acc : List Char) : List Char :=
    match cs with
    | [] => acc.reverse
    | c :: rest =>
        if c.isWhitespace || c == ':' || c == '(' || c == '{' || c == '[' then acc.reverse
        else go rest (c :: acc)
  String.ofList (go (trimStr s).toList [])

def declPrefixes : List (String × String) := [
  ("partial def ", "def"),
  ("def ", "def"),
  ("abbrev ", "abbrev"),
  ("structure ", "structure"),
  ("inductive ", "inductive"),
  ("class ", "class"),
  ("instance ", "instance"),
  ("theorem ", "theorem"),
  ("lemma ", "lemma"),
  ("opaque ", "opaque"),
  ("axiom ", "axiom")
]

def declStart (line : String) : Option (String × String) :=
  let t := trimStr (stripAttributes line)
  if t.startsWith "private " then none
  else
    let t := if t.startsWith "protected " then
        trimStr (String.ofList (t.toList.drop 10))
      else t
    let rec find : List (String × String) → Option (String × String)
      | [] => none
      | (pat, _) :: rest =>
          if t.startsWith pat then
            let after := String.ofList (t.toList.drop pat.toList.length)
            let name := takeName after
            if name.isEmpty then none else some (name, t)
          else find rest
    find declPrefixes

def headerComplete (s : String) : Bool :=
  containsSubstr s ":=" || containsSubstr s " where" || containsSubstr s "deriving"

partial def gatherHeader (pending : List String) (header : String) : String × List String :=
  if headerComplete header then
    (header, pending)
  else
    match pending with
    | [] => (header, [])
    | l :: ls =>
        if (trimStr l).isEmpty then (header, ls)
        else gatherHeader ls (header ++ " " ++ trimStr l)

partial def scanDecls (lines : List String) : List (String × String) :=
  match lines with
  | [] => []
  | line :: rest =>
      let noIndent := match line.toList with
        | [] => false
        | c :: _ => !c.isWhitespace
      match (if noIndent then declStart line else none) with
      | none => scanDecls rest
      | some (name, firstHeader) =>
          let (header, remaining) := gatherHeader rest firstHeader
          (name, header) :: scanDecls remaining

def lastSegment (name : String) : String :=
  match (name.splitOn ".").reverse with
  | last :: _ => last
  | [] => name

def takeType : List Char → List Char
  | [] => []
  | ':' :: '=' :: _ => []
  | 'w' :: 'h' :: 'e' :: 'r' :: 'e' :: _ => []
  | 'd' :: 'e' :: 'r' :: 'i' :: 'v' :: 'i' :: 'n' :: 'g' :: _ => []
  | c :: rest => c :: takeType rest

def returnTypeOf (header : String) : String :=
  let rec scan (cs : List Char) (paren brace bracket : Nat) : Option (List Char) :=
    match cs with
    | [] => none
    | ':' :: '=' :: _ => none
    | ':' :: rest =>
        if paren == 0 && brace == 0 && bracket == 0 then some rest
        else scan rest paren brace bracket
    | '(' :: rest => scan rest (paren + 1) brace bracket
    | ')' :: rest => scan rest (if paren > 0 then paren - 1 else 0) brace bracket
    | '{' :: rest => scan rest paren (brace + 1) bracket
    | '}' :: rest => scan rest paren (if brace > 0 then brace - 1 else 0) bracket
    | '[' :: rest => scan rest paren brace (bracket + 1)
    | ']' :: rest => scan rest paren brace (if bracket > 0 then bracket - 1 else 0)
    | _ :: rest => scan rest paren brace bracket
  match scan header.toList 0 0 0 with
  | some rest => String.ofList (takeType rest)
  | none => ""

def analyzeDecl (name header : String) : List String :=
  let last := lastSegment name
  let ret := returnTypeOf header
  let takesState := containsSubstr header "SseState" || containsSubstr header "ObserveState"
  let forbiddenName :=
    ["pendingLine", "pendingData", "pendingBytes", "pendingCR"].contains last
  let rawReturn := takesState &&
    (containsSubstr ret "List UInt8" || containsSubstr ret "Array UInt8" ||
     containsSubstr ret "ByteArray" || containsSubstr ret "List String")
  (if forbiddenName then [s!"forbidden-name:{name}"] else []) ++
    (if rawReturn then [s!"raw-return:{name}"] else [])

def violationsOfSource (src : String) : List String :=
  let cleaned := stripLineComments (stripBlockComments src)
  let lines := cleaned.splitOn "\n"
  (scanDecls lines).flatMap (fun (name, header) => analyzeDecl name header)

partial def allLeanFiles (root : System.FilePath) : IO (List System.FilePath) := do
  let entries ← System.FilePath.readDir root
  let mut out : List System.FilePath := []
  for entry in entries do
    let p := System.FilePath.mk (entry.root.toString ++ "/" ++ entry.fileName)
    if ← System.FilePath.isDir p then
      let sub ← allLeanFiles p
      out := out ++ sub
    else if entry.fileName.endsWith ".lean" then
      out := out ++ [p]
  pure out

def leakedControl : String :=
  "def leakedLine (s : SseState) : List UInt8 := []\n" ++
  "def leakedData (s : SseState) : List String := []\n" ++
  "def leakedObserve (o : ObserveState) : ByteArray := ByteArray.empty\n"

def allowedControl : String :=
  "def snapshotProbe (s : SseState) : SseSnapshot := snapshot s\n" ++
  "def stepProbe (l : StreamLimits) (s : SseState) (c : ByteArray) : SseState × Nat := foldChunk l s 0 c (fun a _ => a)\n" ++
  "def endProbe (o : ObserveState) : ObserveSnapshot := observeEnd o\n"

def cleanObserverStream : String :=
  "data: {\"model\":\"deepseek-chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi\"}}]}\n\n" ++
  "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
  "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15}}\n\n" ++
  "data: [DONE]\n\n"

def main : IO Unit := do
  let okStream := "data: ok\n\n".toUTF8
  let (sseState, _) := Llm.DeepSeek.Sse.foldChunk StreamLimits.default
    Llm.DeepSeek.Sse.empty 0 okStream (fun a _ => a + 1)
  let sseSnap := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish sseState)
  ensure (sseSnap.observedBytes == 10)
    s!"sse snapshot observedBytes: {sseSnap.observedBytes}"
  ensure (sseSnap.eventCount == 1) s!"sse snapshot eventCount: {sseSnap.eventCount}"
  ensure (sseSnap.breach == none) s!"sse snapshot breach: {repr sseSnap.breach}"
  ensure (!sseSnap.pendingEventAtEnd) "sse snapshot pendingEventAtEnd"

  let observerStream := cleanObserverStream.toUTF8
  let observeState := Llm.DeepSeek.observeChunk StreamLimits.default
    Llm.DeepSeek.observeStart observerStream
  let observeSnap := Llm.DeepSeek.observeEnd observeState
  ensure observeSnap.done s!"observer snapshot done: {observeSnap.done}"
  ensure (observeSnap.observedModel == some "deepseek-chat")
    s!"observer snapshot model: {repr observeSnap.observedModel}"
  ensure (observeSnap.observedBytes == observerStream.size)
    s!"observer snapshot observedBytes: {observeSnap.observedBytes}, expected {observerStream.size}"
  ensure (observeSnap.usage.availability == .complete)
    s!"observer snapshot usage availability: {repr observeSnap.usage.availability}"

  let leakedViolations := violationsOfSource leakedControl
  for name in ["leakedLine", "leakedData", "leakedObserve"] do
    ensure (leakedViolations.any (fun v => containsSubstr v name))
      s!"detector missed planted control {name}: {repr leakedViolations}"
  let allowedViolations := violationsOfSource allowedControl
  ensure allowedViolations.isEmpty
    s!"detector flagged allowed controls: {repr allowedViolations}"

  let repoRoot ← IO.currentDir
  let repoRootS := (← IO.FS.realPath repoRoot).toString
  let tmp0 ← IO.FS.createTempDir
  let tmp ← IO.FS.realPath tmp0
  let tmpS := tmp.toString
  try
    ensure (tmpS != repoRootS && !(tmpS.startsWith (repoRootS ++ "/")))
      s!"temporary directory {tmpS} is inside repository {repoRootS}"

    let affPath ← writeProbe tmp "affirmative" affirmativeProbe
    let affOut ← runLean tmp affPath
    ensure (affOut.exitCode == 0)
      s!"affirmative probe failed with exit {affOut.exitCode}\nstdout:\n{affOut.stdout}\nstderr:\n{affOut.stderr}"

    for (name, expected, source) in negativeProbes do
      let path ← writeProbe tmp name source
      let out ← runLean tmp path
      let diag := out.stderr ++ out.stdout
      ensure (out.exitCode != 0)
        s!"negative probe {name} compiled with exit 0\ndiagnostic:\n{diag}"
      ensure (containsSubstr diag expected)
        s!"negative probe {name} diagnostic did not name {repr expected}\ndiagnostic:\n{diag}"
      ensure (!hasRootReport diag)
        s!"negative probe {name} reported unresolved root or module\ndiagnostic:\n{diag}"

    let llmRoot := System.FilePath.mk (repoRootS ++ "/Llm")
    let files ← allLeanFiles llmRoot
    ensure (files.length > 0) s!"no .lean files found under {llmRoot}"
    for file in files do
      let src ← IO.FS.readFile file
      let vs := violationsOfSource src
      ensure vs.isEmpty
        s!"public declaration violation in {file.toString}: {repr vs}"
  finally
    IO.FS.removeDirAll tmp

  IO.println "C6k: PASS"
