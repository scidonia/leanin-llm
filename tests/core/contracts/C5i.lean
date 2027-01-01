import Llm

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def trimStr (s : String) : String :=
  let dropF := fun (xs : List Char) => List.dropWhile Char.isWhitespace xs
  String.ofList (dropF (List.reverse (dropF (List.reverse s.toList))))

def expectMarker? (source : String) : Option String :=
  let markerPrefix := "-- expect:"
  let rec go (lines : List String) : Option String :=
    match lines with
    | [] => none
    | line :: rest =>
        let trimmed := trimStr line
        if trimmed.startsWith markerPrefix then
          some (trimStr (String.ofList
            (trimmed.toList.drop markerPrefix.toList.length)))
        else go rest
  go (source.splitOn "\n")

def main : IO Unit := do
  let positivePath := "tests/core/opaque/positive-control.lean"
  let positiveSource ← IO.FS.readFile positivePath
  ensure (containsSubstr positiveSource "opaque-ok")
    "positive control source does not contain the opaque-ok marker"

  let negativeDir := System.FilePath.mk "tests/core/opaque/negative"
  let negativeEntries ← negativeDir.walkDir
  let negativeFiles := negativeEntries.toList.filter
    (fun path => path.toString.endsWith ".lean")
  ensure (!negativeFiles.isEmpty)
    "tracked negative probe directory is empty"

  let negSources ← negativeFiles.mapM (fun path => IO.FS.readFile path)
  let allSources := positiveSource :: negSources
  let combined := String.intercalate "\n" allSources

  ensure (containsSubstr combined "Llm.Request.UpstreamRequest"
      || containsSubstr combined "Llm.DeepSeek.UpstreamRequest")
    "tracked probe sources reference no UpstreamRequest type"
  ensure (containsSubstr combined "Llm.DeepSeek.ExchangePlan")
    "tracked probe sources reference no ExchangePlan type"
  ensure (containsSubstr combined "Llm.Request.ValidatedRequest")
    "tracked probe sources reference no ValidatedRequest type"
  ensure (containsSubstr combined "Llm.DeepSeek.Credential")
    "tracked probe sources reference no Credential type"
  ensure (containsSubstr combined "Llm.Deployment.CredentialRef")
    "tracked probe sources reference no CredentialRef type"

  for construct in ["secretValue :=", "labelValue :=", "methodValue :=",
      "requestValue :=", "summaryValue :="] do
    ensure (containsSubstr combined construct)
      s!"tracked probe sources contain no construction probe for {repr construct}"
  for projection in [".secretValue", ".labelValue", ".methodValue", ".bodyValue",
      ".summaryValue", ".requestValue"] do
    ensure (containsSubstr combined projection)
      s!"tracked probe sources contain no projection probe for {repr projection}"
  ensure (containsSubstr combined "repr " && containsSubstr combined "toString ")
    "tracked probe sources contain no printing probe"
  ensure (containsSubstr combined "Llm.Request.bodyBytes"
      && containsSubstr combined ".body")
    "tracked probe sources contain no body-extractor probe"

  let positiveOut ← IO.Process.output {
    cmd := "lean"
    args := #["--run", positivePath]
    inheritEnv := true
  }
  ensure (positiveOut.exitCode == 0)
    s!"positive control failed with exit {positiveOut.exitCode}\nstdout:\n{positiveOut.stdout}\nstderr:\n{positiveOut.stderr}"
  ensure (trimStr positiveOut.stdout == "opaque-ok")
    s!"positive control output: got {repr (trimStr positiveOut.stdout)}, expected {repr "opaque-ok"}"

  for probePath in negativeFiles do
    let probeText := probePath.toString
    let source ← IO.FS.readFile probePath
    let marker ←
      match expectMarker? source with
      | some marker => pure marker
      | none => throw <| IO.userError s!"negative probe {probeText} has no -- expect: marker"
    ensure (!marker.isEmpty)
      s!"negative probe {probeText} has an empty -- expect: marker"
    let out ← IO.Process.output {
      cmd := "lean"
      args := #[probeText]
      inheritEnv := true
    }
    let diag := out.stderr ++ out.stdout
    ensure (out.exitCode != 0)
      s!"negative probe {probeText} compiled with exit 0\ndiagnostic:\n{diag}"
    ensure (!diag.isEmpty)
      s!"negative probe {probeText} produced no diagnostic"
    ensure (containsSubstr diag marker)
      s!"negative probe {probeText} diagnostic did not contain expected marker {repr marker}\ndiagnostic:\n{diag}"
    ensure (!containsSubstr diag "unknown module" && !containsSubstr diag "Unknown module")
      s!"negative probe {probeText} reported an unknown module\ndiagnostic:\n{diag}"
    for root in ["Unknown identifier `Llm.Request`", "Unknown identifier `Llm.DeepSeek`",
        "Unknown identifier `Llm.Deployment`", "Unknown identifier `Llm`"] do
      ensure (!containsSubstr diag root)
        s!"negative probe {probeText} reported {root}\ndiagnostic:\n{diag}"

  IO.println "C5i: PASS"
