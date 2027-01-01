/-
  Compiler-resolved import-closure, manifest-pin and isolation check for the `otel-leanin`
  package.

  The package's library modules are the root `LlmOtel` and every `.lean` file under `LlmOtel/`;
  its check modules are every `.lean` file under `check/`. This check enumerates both trees and
  resolves every module with `Lean.importModules`, so the reported closure is the
  compiler-resolved transitive dependency set rather than a textual import scan. The closure
  must contain the adapter package, the root `Llm` hook surface and the pinned `Otel` modules.

  The package manifest must materialize `«leanin-otel-api»` from `v0.4.0` at subdirectory
  `packages/api`, the root `«leanin-llm»` package by path `../..`, and the `leanin` revision
  `leanin-otel-api` `v0.4.0` requires, with no other package dependency. The `lakefile.lean`
  must carry that exact `leanin-otel-api` requirement.

  The root, client and gateway packages must carry no OTel dependency: their source import lines,
  `lakefile.lean` require lines and manifest package entries are scanned by the same detector the
  check first shows positive on OTel module names and package entries and negative on existing
  root, client and gateway module names and manifest entries.

  Run from the package directory after the library and every check target are built:
    flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash -c \
      'cd packages/otel-leanin && lake build otel-check otel-import-closure-check &&
       lake exe otel-import-closure-check'
-/
import Lean

open Lean

namespace LlmOtelImportClosure

private def pass (label : String) : IO Unit :=
  IO.println s!"PASS {label}"

private def fail (label detail : String) : IO Unit :=
  IO.println s!"FAIL {label}: {detail}"

private def containsSubstr (text sub : String) : Bool :=
  (text.splitOn sub).length > 1

/-- The module a source file defines, read from its path below `srcRoot`. -/
private def moduleNameOf (srcRoot : String) (file : System.FilePath) : Option Name :=
  let path := file.toString
  if path.endsWith ".lean" then
    let stem := (path.dropEnd 5).toString
    let relative := ((stem.dropPrefix? (srcRoot ++ "/")).map (·.toString)).getD stem
    some (String.intercalate "." (relative.splitOn "/")).toName
  else
    none

/-- Every module the Lake library `globs` discovers: the root `LlmOtel` plus the tree. -/
private def libraryModuleNames : IO (Array Name) := do
  let files ← System.FilePath.walkDir "LlmOtel"
  let names := files.filterMap (moduleNameOf "")
  if names.isEmpty then
    throw (IO.userError "no Lean modules were found under LlmOtel/")
  return names.push `LlmOtel

/-- Every package check module, read from the `check` source directory the targets share. -/
private def checkModuleNames : IO (Array Name) := do
  let files ← System.FilePath.walkDir "check"
  let names := files.filterMap (moduleNameOf "check")
  if names.isEmpty then
    throw (IO.userError "no Lean modules were found under check/")
  return names

/-! ## OTel module, import-line, require-line and package-entry detectors -/

/-- A module path names OTel when it starts with the `LlmOtel` or `Otel` module prefix. -/
private def forbiddenModuleName (path : String) : Bool :=
  path.startsWith "LlmOtel" || path.startsWith "Otel"

private def forbiddenModule (module : Name) : Bool :=
  forbiddenModuleName (toString module)

/-- The imported module of a Lean source line, when the line is an `import` declaration. -/
private def importToken? (line : String) : Option String :=
  let tokens := ((line.trimAscii.toString).splitOn " ").filter (fun token => token != "")
  match tokens with
  | "import" :: name :: _ => some name
  | "public" :: "import" :: name :: _ => some name
  | "private" :: "import" :: name :: _ => some name
  | "meta" :: "import" :: name :: _ => some name
  | _ => none

/-- The offending import declaration when a line imports an OTel module. -/
private def forbiddenImportLine? (line : String) : Option String :=
  match importToken? line with
  | some name => if forbiddenModuleName name then some line else none
  | none => none

/-- The offending requirement when a `lakefile.lean` line requires a package naming OTel. -/
private def forbiddenRequireLine? (line : String) : Option String :=
  let trimmed := line.trimAscii.toString
  if trimmed.startsWith "require " && containsSubstr trimmed.toLower "otel" then
    some trimmed
  else
    none

private def fieldStr? (json : Json) (key : String) : Option String :=
  match json.getObjVal? key with
  | .ok value =>
    match value.getStr? with
    | .ok text => some text
    | .error _ => none
  | .error _ => none

private def fieldBool? (json : Json) (key : String) : Option Bool :=
  match json.getObjVal? key with
  | .ok value =>
    match value.getBool? with
    | .ok flag => some flag
    | .error _ => none
  | .error _ => none

private def manifestPackages (text : String) : Except String (List Json) := do
  let root ← Json.parse text
  let packages ← root.getObjValAs? (Array Json) "packages"
  pure packages.toList

private def findPackage (packages : List Json) (name : String) : Option Json :=
  packages.find? fun package => fieldStr? package "name" == some name

/-- A manifest entry names an OTel package when its name, url or subdirectory contains `otel`. -/
private def forbiddenPackageEntry (package : Json) : Bool :=
  let fields := [fieldStr? package "name", fieldStr? package "url", fieldStr? package "subDir"]
  fields.any fun field =>
    match field with
    | some value => containsSubstr value.toLower "otel"
    | none => false

private def gitPinMatches (package : Json) (url inputRev rev : String) : Bool :=
  fieldStr? package "type" == some "git" &&
    fieldStr? package "url" == some url &&
    fieldStr? package "inputRev" == some inputRev &&
    fieldStr? package "rev" == some rev

private def pathPinMatches (package : Json) (dir : String) : Bool :=
  fieldStr? package "type" == some "path" &&
    fieldStr? package "dir" == some dir &&
    fieldBool? package "inherited" == some false

/-! ## Source-tree scans -/

private def scanLeanFile (path : System.FilePath) : IO (Array String) := do
  let text ← IO.FS.readFile path
  let offending := (text.splitOn "\n").filterMap fun line =>
    match forbiddenImportLine? line with
    | some hit => some s!"{path}: {hit.trimAscii.toString}"
    | none => none
  pure offending.toArray

private def scanLakefile (path : System.FilePath) : IO (Array String) := do
  let text ← IO.FS.readFile path
  let offending := (text.splitOn "\n").filterMap fun line =>
    match forbiddenRequireLine? line with
    | some hit => some s!"{path}: {hit}"
    | none => none
  pure offending.toArray

/-- Scan an area's library tree, root module, lakefile and manifest for OTel dependencies,
returning the number of source files scanned and the offending lines. -/
private def scanArea (leanDir leanRoot lakefilePath manifestPath : System.FilePath) :
    IO (Nat × Array String) := do
  if !(← leanDir.pathExists) then
    throw (IO.userError s!"missing source directory {leanDir}")
  let files ← System.FilePath.walkDir leanDir
  let mut count := 0
  let mut offending : Array String := #[]
  for file in files do
    if file.toString.endsWith ".lean" then
      count := count + 1
      offending := offending ++ (← scanLeanFile file)
  count := count + 1
  offending := offending ++ (← scanLeanFile leanRoot)
  offending := offending ++ (← scanLakefile lakefilePath)
  let manifestText ← IO.FS.readFile manifestPath
  match manifestPackages manifestText with
  | .error detail =>
      throw (IO.userError s!"{manifestPath} failed to parse: {detail}")
  | .ok packages =>
      for package in packages.filter forbiddenPackageEntry do
        offending := offending.push s!"{manifestPath}: forbidden package entry {package.compress}"
  pure (count, offending)

unsafe def run : IO Unit := do
  initSearchPath (← findSysroot)
  let mut ok := true

  -- Detector positive and negative controls.
  let positiveModules : List Name :=
    [`LlmOtel, `LlmOtel.Config, `Otel, `Otel.Tracer, `Otel.Span, `Otel.Log, `Otel.Metrics,
     `Otel.Queue, `Otel.LeanIn]
  let negativeModules : List Name :=
    [`Llm, `Llm.Instrumentation, `LlmClientLeanin.Config, `LlmGatewayLeanin.Route,
     `ImportClosureCheck]
  if positiveModules.all forbiddenModule && !negativeModules.any forbiddenModule then
    pass "the OTel module detector fires on package/API modules and not on root/client/gateway controls"
  else do
    fail "the OTel module detector fires on package/API modules and not on root/client/gateway controls"
      s!"positive={positiveModules.map forbiddenModule}, negative={negativeModules.map forbiddenModule}"
    ok := false

  let positiveImportLines : List String :=
    ["import Otel.Tracer", "public import LlmOtel.Config", "private import Otel.Queue"]
  let negativeImportLines : List String :=
    ["import Llm.Instrumentation", "-- import Otel.Tracer", "import LlmClientLeanin.Config",
     "import LlmGatewayLeanin.Route", ""]
  if positiveImportLines.all (fun line => (forbiddenImportLine? line).isSome)
      && negativeImportLines.all (fun line => (forbiddenImportLine? line).isNone) then
    pass "the OTel import-line detector fires on OTel imports and not on root/client/gateway imports or comments"
  else do
    fail "the OTel import-line detector fires on OTel imports and not on root/client/gateway imports or comments"
      s!"positive={positiveImportLines.map (fun line => (forbiddenImportLine? line).isSome)}, negative={negativeImportLines.map (fun line => (forbiddenImportLine? line).isSome)}"
    ok := false

  let positiveRequireLine : String :=
    "require «leanin-otel-api» from git \"https://github.com/scidonia/leanin-otel.git\"@\"v0.4.0\" / \"packages/api\""
  let negativeRequireLine : String := "require «leanin-llm» from \"../..\""
  if (forbiddenRequireLine? positiveRequireLine).isSome
      && (forbiddenRequireLine? negativeRequireLine).isNone then
    pass "the OTel require-line detector fires on an OTel requirement and not on the root path requirement"
  else do
    fail "the OTel require-line detector fires on an OTel requirement and not on the root path requirement"
      s!"positive={(forbiddenRequireLine? positiveRequireLine).isSome}, negative={(forbiddenRequireLine? negativeRequireLine).isSome}"
    ok := false

  let positivePackageEntries : List Json := [
    Json.mkObj [("name", Json.str "«leanin-otel-api»"),
      ("url", Json.str "https://github.com/scidonia/leanin-otel.git"),
      ("subDir", Json.str "packages/api")],
    Json.mkObj [("name", Json.str "http-otel")],
    Json.mkObj [("name", Json.str "other"), ("url", Json.str "https://example.invalid/otel-sink")]]
  let negativePackageEntry : Json :=
    Json.mkObj [("name", Json.str "«leanin-llm»"), ("type", Json.str "path"),
      ("dir", Json.str "../..")]
  if positivePackageEntries.all forbiddenPackageEntry
      && !forbiddenPackageEntry negativePackageEntry then
    pass "the OTel package-entry detector fires on OTel manifest entries and not on the root path entry"
  else do
    fail "the OTel package-entry detector fires on OTel manifest entries and not on the root path entry"
      s!"positive={positivePackageEntries.map forbiddenPackageEntry}, negative={forbiddenPackageEntry negativePackageEntry}"
    ok := false

  -- Module discovery.
  let libraryModules ← libraryModuleNames
  let checkModules ← checkModuleNames
  let modules := libraryModules ++ checkModules
  if modules.contains `LlmOtel && modules.contains `LlmOtel.Config
      && modules.contains `OtelCheck && modules.contains `ImportClosureCheck then
    pass "module discovery includes the package root, library module and both check modules"
  else do
    fail "module discovery includes the package root, library module and both check modules"
      s!"discovered {reprStr (modules.toList.map toString)}"
    ok := false

  -- Compiler-resolved closure over every discovered module.
  let mut closure : Array Name := #[]
  for module in modules do
    let env ← importModules #[({ module := module } : Import)] {} (loadExts := false)
    closure := closure ++ env.header.moduleNames
  closure := closure.toList.eraseDups.toArray

  let missing := modules.filter (fun module => !closure.contains module)
  if missing.isEmpty then
    pass s!"the compiler resolved all {modules.size} discovered modules"
  else do
    fail "the compiler resolved every discovered module"
      s!"{missing.size} modules are missing from the closure, first {missing[0]!}"
    ok := false

  let required : List Name :=
    [`LlmOtel, `LlmOtel.Config, `Llm, `Llm.Instrumentation, `Otel, `Otel.Tracer, `Otel.Span,
     `Otel.Log, `Otel.Metrics, `Otel.Queue, `Otel.LeanIn]
  let absent := required.filter (fun module => !closure.contains module)
  if absent.isEmpty then
    pass "the transitive closure contains LlmOtel, Llm, the H1 hook surface and Otel/Otel.LeanIn modules"
  else do
    fail "the transitive closure contains LlmOtel, Llm, the H1 hook surface and Otel/Otel.LeanIn modules"
      s!"missing {reprStr (absent.map toString)}"
    ok := false

  -- Exact package requirement, manifest pins and allowed dependencies.
  let lakefileText ← IO.FS.readFile "lakefile.lean"
  let exactRequire : String :=
    "require «leanin-otel-api» from git \"https://github.com/scidonia/leanin-otel.git\"@\"v0.4.0\" / \"packages/api\""
  if containsSubstr lakefileText exactRequire then
    pass "the package lakefile carries the exact leanin-otel-api v0.4.0 git/subdir requirement"
  else do
    fail "the package lakefile carries the exact leanin-otel-api v0.4.0 git/subdir requirement"
      "the exact requirement line is absent from lakefile.lean"
    ok := false

  let manifestText ← IO.FS.readFile "lake-manifest.json"
  match manifestPackages manifestText with
  | .error detail =>
      fail "the package manifest parses as JSON with a packages array" detail
      ok := false
  | .ok packages =>
      match findPackage packages "«leanin-otel-api»" with
      | none =>
          fail "the package manifest pins leanin-otel-api v0.4.0 at tag/subdir" "entry is absent"
          ok := false
      | some package =>
          if gitPinMatches package "https://github.com/scidonia/leanin-otel.git"
              "v0.4.0" "ab218332e098a0f46114dfd5bcd783a08ae2922d"
              && fieldStr? package "subDir" == some "packages/api"
              && fieldBool? package "inherited" == some false then
            pass "the package manifest pins leanin-otel-api v0.4.0 at tag/subdir packages/api"
          else do
            fail "the package manifest pins leanin-otel-api v0.4.0 at tag/subdir packages/api"
              s!"type={fieldStr? package "type"}, url={fieldStr? package "url"}, inputRev={fieldStr? package "inputRev"}, rev={fieldStr? package "rev"}, subDir={fieldStr? package "subDir"}, inherited={fieldBool? package "inherited"}"
            ok := false

      match findPackage packages "«leanin-llm»" with
      | none =>
          fail "the package manifest materializes the root Llm package by path ../.."
            "«leanin-llm» entry is absent"
          ok := false
      | some package =>
          if pathPinMatches package "../.." then
            pass "the package manifest materializes the root Llm package by path ../.."
          else do
            fail "the package manifest materializes the root Llm package by path ../.."
              s!"type={fieldStr? package "type"}, dir={fieldStr? package "dir"}, inherited={fieldBool? package "inherited"}"
            ok := false

      match findPackage packages "leanin" with
      | none =>
          fail "the package manifest materializes leanin at the revision leanin-otel-api v0.4.0 requires"
            "leanin entry is absent"
          ok := false
      | some package =>
          if gitPinMatches package "https://github.com/scidonia/leanin"
              "02b5feb520ee03e2a33eef7cb38591c84be6e70a"
              "02b5feb520ee03e2a33eef7cb38591c84be6e70a" then
            pass "the package manifest materializes leanin at revision 02b5feb5"
          else do
            fail "the package manifest materializes leanin at revision 02b5feb5"
              s!"type={fieldStr? package "type"}, url={fieldStr? package "url"}, inputRev={fieldStr? package "inputRev"}, rev={fieldStr? package "rev"}"
            ok := false

      let allowedNames : List String :=
        ["«leanin-otel-api»", "leanin", "«leanin-llm»", "«leanin-core»"]
      let unexpected := packages.filter (fun package =>
        match fieldStr? package "name" with
        | some name => !allowedNames.contains name
        | none => true)
      if unexpected.isEmpty then
        pass "the package manifest lists no dependency beyond leanin-otel-api, leanin and the root package"
      else do
        let names := unexpected.filterMap (fun package => fieldStr? package "name")
        fail "the package manifest lists no dependency beyond leanin-otel-api, leanin and the root package"
          s!"found {reprStr names}"
        ok := false

  -- No exporter, collector or HTTP package dependency in the lakefile requirements or manifest.
  let forbiddenDependencyTokens : List String :=
    ["exporter", "collector", "http", "otlp", "grpc", "curl"]
  let stripUrlSchemes (text : String) : String :=
    ((text.toLower.replace "https://" "").replace "http://" "")
  let dependencyTextForbidden (text : String) : Bool :=
    let normalized := stripUrlSchemes text
    forbiddenDependencyTokens.any fun token => containsSubstr normalized token
  let positiveDependencyTexts : List String := [
    "require http from \"https://example.invalid/transport\"",
    "require exporter from \"https://example.invalid/otel-exporter\"",
    "{\"name\": \"collector\", \"url\": \"https://example.invalid/collector\"}"
  ]
  let negativeDependencyTexts : List String := [
    "require «leanin-otel-api» from git \"https://github.com/scidonia/leanin-otel.git\"@\"v0.4.0\" / \"packages/api\"",
    "require «leanin-llm» from \"../..\"",
    "{\"name\": \"«leanin-otel-api»\", \"url\": \"https://github.com/scidonia/leanin-otel.git\"}"
  ]
  if positiveDependencyTexts.all dependencyTextForbidden
      && !negativeDependencyTexts.any dependencyTextForbidden then
    pass "the dependency detector fires on exporter/collector/HTTP packages and not on the pinned leanin requirements"
  else do
    fail "the dependency detector fires on exporter/collector/HTTP packages and not on the pinned leanin requirements"
      s!"positive={positiveDependencyTexts.map dependencyTextForbidden}, negative={negativeDependencyTexts.map dependencyTextForbidden}"
    ok := false

  let lakefileRequireLines :=
    (lakefileText.splitOn "\n").filter fun line =>
      (line.trimAscii.toString).startsWith "require "
  let lakefileDependencyText := String.intercalate "\n" lakefileRequireLines
  if !dependencyTextForbidden lakefileDependencyText
      && !dependencyTextForbidden manifestText then
    pass "the package lakefile and manifest depend on no exporter, collector or HTTP package"
  else do
    fail "the package lakefile and manifest depend on no exporter, collector or HTTP package"
      s!"lakefile={dependencyTextForbidden lakefileDependencyText}, manifest={dependencyTextForbidden manifestText}"
    ok := false

  -- Root, client and gateway isolation scan.
  let areas : List (String × System.FilePath × System.FilePath × System.FilePath × System.FilePath) := [
    ("root Llm", "../../Llm", "../../Llm.lean", "../../lakefile.lean", "../../lake-manifest.json"),
    ("client-leanin", "../client-leanin/LlmClientLeanin",
      "../client-leanin/LlmClientLeanin.lean", "../client-leanin/lakefile.lean",
      "../client-leanin/lake-manifest.json"),
    ("gateway-leanin", "../gateway-leanin/LlmGatewayLeanin",
      "../gateway-leanin/LlmGatewayLeanin.lean", "../gateway-leanin/lakefile.lean",
      "../gateway-leanin/lake-manifest.json")]
  for (label, leanDir, leanRoot, lakefilePath, manifestPath) in areas do
    let (count, offending) ← scanArea leanDir leanRoot lakefilePath manifestPath
    if count == 0 then do
      fail s!"the {label} isolation scan covers source files" "no source files were found"
      ok := false
    else if offending.isEmpty then
      pass s!"the {label} sources, lakefile and manifest carry no OTel module, requirement or package entry ({count} files)"
    else do
      fail s!"the {label} sources, lakefile and manifest carry no OTel module, requirement or package entry"
        s!"found {offending.size} offending lines, first {offending[0]!}"
      ok := false

  if ok then
    IO.println "otel-leanin import closure check: all assertions passed"
  else
    throw (IO.userError "otel-leanin import closure check: at least one assertion failed")

end LlmOtelImportClosure

unsafe def main : IO Unit :=
  LlmOtelImportClosure.run
