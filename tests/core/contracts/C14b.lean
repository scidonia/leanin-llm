import Lean

open Lean

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (text sub : String) : Bool :=
  (text.splitOn sub).length > 1

def forbiddenModule (module : Name) : Bool :=
  let path := toString module
  let lower := path.toLower
  let first := ((path.splitOn ".").head?).getD path
  containsSubstr lower "otel" ||
    containsSubstr lower "leanin" ||
    containsSubstr lower "gateway" ||
    first.toLower.startsWith "http"

def moduleNameOfFile (file : System.FilePath) : Option Name :=
  let path := file.toString
  if path.endsWith ".lean" then
    let stem := (path.dropEnd 5).toString
    let stem := ((stem.dropPrefix? "./").map (·.toString)).getD stem
    some (String.intercalate "." (stem.splitOn "/")).toName
  else
    none

def runDiscovery : IO (List Name) := do
  ensure (← System.FilePath.pathExists "Llm.lean") "root Llm.lean is missing"
  ensure (moduleNameOfFile "Llm.lean" == some `Llm)
    "root Llm.lean does not map to module Llm"
  ensure (moduleNameOfFile "Llm/X/Y.lean" == some `Llm.X.Y)
    "nested module path mapping is incorrect"
  let files ← System.FilePath.walkDir "Llm"
  let fileList := files.toList
  let leanFiles := fileList.filter (fun file => file.toString.endsWith ".lean")
  ensure (!leanFiles.isEmpty) "no Lean modules were discovered under Llm/"
  let names := leanFiles.filterMap moduleNameOfFile
  ensure (names.length == leanFiles.length)
    "a discovered .lean file did not map to a module name"
  for (file, name) in leanFiles.zip names do
    let derived := String.intercalate "/" (name.toString.splitOn ".") ++ ".lean"
    let actual := ((file.toString.dropPrefix? "./").map (·.toString)).getD file.toString
    ensure (derived == actual)
      s!"module path round-trip failed for {file}: derived {derived}, actual {actual}"
  let discovered := (`Llm :: names).eraseDups
  for required in [`Llm, `Llm.Instrumentation, `Llm.Lifecycle, `Llm.Deployment,
      `Llm.Request, `Llm.DeepSeek] do
    ensure (discovered.contains required)
      s!"module discovery is missing {required}"
  pure discovered

def fieldStr? (json : Json) (key : String) : Option String :=
  match json.getObjVal? key with
  | .ok value =>
    match value.getStr? with
    | .ok text => some text
    | .error _ => none
  | .error _ => none

def forbiddenPackageEntry (package : Json) : Bool :=
  let fields := [fieldStr? package "name", fieldStr? package "url",
    fieldStr? package "subDir"]
  let tokens := ["otel", "leanin", "http-server-leanin", "http-otel",
    "leanin-otel-api", "gateway"]
  fields.any fun field =>
    match field with
    | some value =>
      let lower := value.toLower
      tokens.any fun token => containsSubstr lower token
    | none => false

def packageName? (package : Json) : Option String :=
  fieldStr? package "name"

unsafe def run : IO Unit := do
  initSearchPath (← findSysroot)

  -- 1. Discovery.
  let discovered ← runDiscovery
  IO.println s!"PASS discovery: {discovered.length} modules including Llm, Llm.Instrumentation, Llm.Lifecycle, Llm.Deployment, Llm.Request and Llm.DeepSeek"

  -- 2. Forbidden-module detector controls (both controls before any absence).
  let positiveModuleControls : List Name := [
    `Otel, `Otel.Tracer, `LlmOtel, `LlmOtel.Adapter, `LeanIn.Runtime.Basic,
    `LeanIn.Http.Client, `Http.Server, `HttpServerLeanin.Server,
    `LlmGatewayLeanin, `LlmGatewayLeanin.Route]
  let negativeModuleControls : List Name := [
    `Llm, `Llm.Instrumentation, `Llm.Lifecycle, `Llm.Deployment, `Llm.Request,
    `Llm.DeepSeek.Plan, `Init, `Std]
  ensure (positiveModuleControls.all forbiddenModule)
    s!"forbidden-module detector failed affirmative controls: {repr (positiveModuleControls.map (fun m => (toString m, forbiddenModule m)))}"
  ensure (!negativeModuleControls.any forbiddenModule)
    s!"forbidden-module detector failed negative controls: {repr (negativeModuleControls.map (fun m => (toString m, forbiddenModule m)))}"
  IO.println "PASS forbidden-module detector controls"

  -- 3. Compiler-resolved root closure and per-module closure.
  let rootEnv ← importModules #[({ module := `Llm } : Import)] {} (loadExts := false)
  let rootClosure := rootEnv.header.moduleNames.toList
  for required in [`Llm, `Llm.Lifecycle, `Llm.Deployment, `Llm.Request,
      `Llm.DeepSeek, `Llm.Instrumentation] do
    ensure (rootClosure.contains required)
      s!"root Llm compiler closure is missing {required}"
  ensure (rootClosure.contains `Llm.Instrumentation)
    "root Llm compiler closure is missing Llm.Instrumentation (root Llm.lean import line)"
  IO.println "PASS root Llm closure contains Llm.Lifecycle, Llm.Deployment, Llm.Request, Llm.DeepSeek and Llm.Instrumentation"

  let mut closureArr := rootEnv.header.moduleNames
  for module in discovered do
    let env ← importModules #[({ module := module } : Import)] {} (loadExts := false)
    closureArr := closureArr ++ env.header.moduleNames
  let closure := closureArr.toList.eraseDups
  let missingModules := discovered.filter (fun module => !closure.contains module)
  ensure (missingModules.isEmpty)
    s!"discovered modules missing from the resolved closure: {repr (missingModules.map toString)}"
  IO.println s!"PASS all {discovered.length} discovered modules resolved by the compiler"

  -- 4. Closed core closure contains no forbidden module.
  let offending := closure.filter forbiddenModule
  ensure (offending.isEmpty)
    s!"{closure.length}-module closure contains forbidden modules: {repr (offending.map toString)}"
  IO.println s!"PASS {closure.length}-module closure contains 0 forbidden modules"

  -- 5. Root manifest has no forbidden package entry.
  let manifestText ← IO.FS.readFile "lake-manifest.json"
  match Json.parse manifestText with
  | .error detail =>
      throw <| IO.userError s!"root lake-manifest.json failed to parse: {detail}"
  | .ok rootJson =>
      match rootJson.getObjValAs? (Array Json) "packages" with
      | .error detail =>
          throw <| IO.userError s!"root lake-manifest.json packages array is missing: {detail}"
      | .ok packages =>
          let positiveEntries : List Json := [
            Json.mkObj [("name", Json.str "leanin-otel-api"),
              ("url", Json.str "https://example.invalid/leanin-otel-api")],
            Json.mkObj [("name", Json.str "LlmOtel")],
            Json.mkObj [("name", Json.str "llm-core"),
              ("url", Json.str "https://example.invalid/http-otel")],
            Json.mkObj [("name", Json.str "llm-gateway")]]
          let safeEntry := Json.mkObj [
            ("name", Json.str "llm-core"),
            ("url", Json.str "https://example.invalid/llm-core")]
          ensure (positiveEntries.all forbiddenPackageEntry)
            "forbidden-package-entry detector failed affirmative controls"
          ensure (!forbiddenPackageEntry safeEntry)
            "forbidden-package-entry detector failed negative control"
          IO.println "PASS manifest forbidden-package-entry detector controls"

          let flagged := packages.toList.filter forbiddenPackageEntry
          let actualNames := packages.toList.filterMap packageName?
          ensure (flagged.isEmpty)
            s!"root manifest contains forbidden package entries: {repr actualNames}"
          IO.println s!"PASS root manifest contains no forbidden package entry (packages: {repr actualNames})"

  IO.println "C14b: PASS"

unsafe def main : IO Unit :=
  run
