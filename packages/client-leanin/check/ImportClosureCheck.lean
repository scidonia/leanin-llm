/-
  Compiler-resolved import-closure and manifest check for the `client-leanin` package.

  The package's library modules are exactly the root `LlmClientLeanin` and every `.lean` file
  under `LlmClientLeanin/`, which is how the Lake `globs` discovers them. Its check modules are
  every `.lean` file under `check/`, the `srcDir` the executable targets share. This check
  enumerates both trees and resolves every module with `Lean.importModules`: each check module is
  an executable root with its own `main`, so each module is resolved in its own environment, and
  their union is the package's compiler-resolved transitive closure rather than a textual import
  scan. The closure must contain the package and its LeanIn/Http dependencies and no gateway,
  OTel, or HTTP-server module. The forbidden-module detector is first applied to known-positive
  names and to package modules, so an absence reported below is an absence observed by a
  detector that is shown to fire.

  The package manifest must materialize the pinned dependencies (`leanin`, `http`,
  `transport-leanin`, inherited `sc_tls`, root `Llm` by path) and list no gateway, server, or
  OTel package.

  Run from the package directory after the library and every check target are built:
    flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash -c \
      'cd packages/client-leanin && lake build client-import-closure-check &&
       lake exe client-import-closure-check'
-/
import Lean

open Lean

namespace LlmClientLeaninImportClosure

private def pass (label : String) : IO Unit :=
  IO.println s!"PASS {label}"

private def fail (label detail : String) : IO Unit :=
  IO.println s!"FAIL {label}: {detail}"

/-- The module a source file defines, read from its path below `srcRoot`. -/
private def moduleNameOf (srcRoot : String) (file : System.FilePath) : Option Name :=
  let path := file.toString
  if path.endsWith ".lean" then
    let stem := (path.dropEnd 5).toString
    let relative := ((stem.dropPrefix? (srcRoot ++ "/")).map (·.toString)).getD stem
    some (String.intercalate "." (relative.splitOn "/")).toName
  else
    none

/-- Every module the Lake library `globs` discovers: the root `LlmClientLeanin` plus the tree. -/
private def libraryModuleNames : IO (Array Name) := do
  let files ← System.FilePath.walkDir "LlmClientLeanin"
  let names := files.filterMap (moduleNameOf "")
  if names.isEmpty then
    throw (IO.userError "no Lean modules were found under LlmClientLeanin/")
  return names.push `LlmClientLeanin

/-- Every package check module, read from the `check` source directory the targets share. -/
private def checkModuleNames : IO (Array Name) := do
  let files ← System.FilePath.walkDir "check"
  let names := files.filterMap (moduleNameOf "check")
  if names.isEmpty then
    throw (IO.userError "no Lean modules were found under check/")
  return names

/-- The forbidden module families: gateway, OTel, HTTP server, `LeanIn.Http`, and `Http.Server`. -/
private def forbidden (module : Name) : Bool :=
  let path := toString module
  let pref (p : String) : Bool := path == p || path.startsWith (p ++ ".")
  path.startsWith "LlmGateway" || path.startsWith "LlmOtel" ||
    path.startsWith "HttpServerLeanin" || path.startsWith "Otel" ||
    pref "LeanIn.Http" || pref "Http.Server"

private def containsSubstr (text sub : String) : Bool :=
  (text.splitOn sub).length > 1

/-! ## Manifest helpers -/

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

/-- A manifest entry is forbidden when its name, url or subdirectory names a gateway, HTTP
server, or OTel package. -/
private def forbiddenPackageEntry (package : Json) : Bool :=
  let fields := [fieldStr? package "name", fieldStr? package "url", fieldStr? package "subDir"]
  let tokens := ["http-server-leanin", "http-otel", "leanin-otel-api", "gateway", "otel"]
  fields.any fun field =>
    match field with
    | some value =>
      let lower := value.toLower
      tokens.any fun token => containsSubstr lower token
    | none => false

private def gitPinMatches (package : Json) (url inputRev rev : String) : Bool :=
  fieldStr? package "type" == some "git" &&
    fieldStr? package "url" == some url &&
    fieldStr? package "inputRev" == some inputRev &&
    fieldStr? package "rev" == some rev

unsafe def run : IO Unit := do
  initSearchPath (← findSysroot)
  let mut ok := true

  -- Detector positive and negative controls.
  let positiveControls : List Name :=
    [`LlmGatewayLeanin, `LlmOtel, `HttpServerLeanin, `Otel.Tracer]
  let negativeControls : List Name :=
    [`LlmClientLeanin, `LlmClientLeanin.Error, `LlmClientLeanin.Config, `ImportClosureCheck]
  if positiveControls.all forbidden && !negativeControls.any forbidden then
    pass "the forbidden-module detector fires on gateway/OTel/server controls and not on package modules"
  else do
    fail "the forbidden-module detector fires on gateway/OTel/server controls and not on package modules"
      s!"positive={positiveControls.map forbidden}, negative={negativeControls.map forbidden}"
    ok := false

  -- Module discovery.
  let libraryModules ← libraryModuleNames
  let checkModules ← checkModuleNames
  let modules := libraryModules ++ checkModules
  if modules.contains `LlmClientLeanin && modules.contains `LlmClientLeanin.Error
      && modules.contains `LlmClientLeanin.Config && modules.contains `ImportClosureCheck then
    pass "module discovery includes the package root, library modules and the check module"
  else do
    fail "module discovery includes the package root, library modules and the check module"
      s!"discovered {reprStr (modules.toList.map toString)}"
    ok := false

  -- Compiler-resolved closure over every discovered module.
  let mut closure : Array Name := #[]
  for module in modules do
    let env ← importModules #[({ module := module } : Import)] {} (loadExts := false)
    closure := closure ++ env.header.moduleNames
  closure := closure.toList.eraseDups.toArray

  let missing := modules.filter fun module => !closure.contains module
  if missing.isEmpty then
    pass s!"the compiler resolved all {modules.size} discovered modules"
  else do
    fail "the compiler resolved every discovered module"
      s!"{missing.size} modules are missing from the closure, first {missing[0]!}"
    ok := false

  -- Required dependency modules appear in the closure.
  let required : List Name :=
    [`LlmClientLeanin, `TransportLeanin.Client.Standalone, `LeanIn.Runtime.Basic, `Http.Value]
  let absent := required.filter fun module => !closure.contains module
  if absent.isEmpty then
    pass "the transitive closure contains LlmClientLeanin, TransportLeanin.Client.Standalone, LeanIn.Runtime.Basic and Http.Value"
  else do
    fail "the transitive closure contains the required package and dependency modules"
      s!"missing {reprStr (absent.map toString)}"
    ok := false

  -- No forbidden module appears in the closure.
  let offending := closure.filter forbidden
  if offending.isEmpty then
    pass s!"the {closure.size}-module transitive closure contains no gateway, OTel, HTTP-server, LeanIn.Http or Http.Server module"
  else do
    fail "the transitive closure contains no gateway, OTel, HTTP-server, LeanIn.Http or Http.Server module"
      s!"found {offending.size} forbidden modules, first {offending[0]!}"
    ok := false

  -- Manifest pins and absence of forbidden package entries.
  let manifestText ← IO.FS.readFile "lake-manifest.json"
  match manifestPackages manifestText with
  | .error detail =>
      fail "the package manifest parses as JSON with a packages array" detail
      ok := false
  | .ok packages =>
      let forbiddenEntries := packages.filter forbiddenPackageEntry
      if forbiddenEntries.isEmpty then
        pass "the package manifest contains no gateway, HTTP-server or OTel entry"
      else do
        let names := forbiddenEntries.filterMap fun package => fieldStr? package "name"
        fail "the package manifest contains no gateway, HTTP-server or OTel entry"
          s!"found {reprStr names}"
        ok := false

      match findPackage packages "«leanin-llm»" with
      | none =>
          fail "the package manifest materializes the root Llm package by path"
            "«leanin-llm» entry is absent"
          ok := false
      | some package =>
          if fieldStr? package "type" == some "path" && fieldStr? package "dir" == some "../.."
              && fieldBool? package "inherited" == some false then
            pass "the package manifest materializes the root Llm package by path ../.."
          else do
            fail "the package manifest materializes the root Llm package by path ../.."
              s!"type={fieldStr? package "type"}, dir={fieldStr? package "dir"}, inherited={fieldBool? package "inherited"}"
            ok := false

      match findPackage packages "leanin" with
      | none =>
          fail "the package manifest pins leanin v0.37.0 at the expected revision"
            "leanin entry is absent"
          ok := false
      | some package =>
          let good := gitPinMatches package "https://github.com/scidonia/leanin"
            "v0.37.0" "2e26b6a4ba14334a3b6ccef70828019dda986a52"
          if good then
            pass "the package manifest pins leanin v0.37.0 at revision 2e26b6a4"
          else do
            fail "the package manifest pins leanin v0.37.0 at revision 2e26b6a4"
              s!"type={fieldStr? package "type"}, url={fieldStr? package "url"}, inputRev={fieldStr? package "inputRev"}, rev={fieldStr? package "rev"}"
            ok := false

      match findPackage packages "http" with
      | none =>
          fail "the package manifest pins http v0.37.0 at the expected revision"
            "http entry is absent"
          ok := false
      | some package =>
          let good := gitPinMatches package "https://github.com/scidonia/sc-http-lean.git"
            "v0.37.0" "ee7b6633fe11a0d0e754cdb1200ddca83d383b18" &&
            (fieldStr? package "subDir").isNone
          if good then
            pass "the package manifest pins http v0.37.0 at revision ee7b6633"
          else do
            fail "the package manifest pins http v0.37.0 at revision ee7b6633"
              s!"type={fieldStr? package "type"}, url={fieldStr? package "url"}, inputRev={fieldStr? package "inputRev"}, rev={fieldStr? package "rev"}, subDir={fieldStr? package "subDir"}"
            ok := false

      match findPackage packages "«transport-leanin»" with
      | none =>
          fail "the package manifest pins transport-leanin v0.37.0 at the expected revision"
            "«transport-leanin» entry is absent"
          ok := false
      | some package =>
          let good := gitPinMatches package "https://github.com/scidonia/sc-http-lean.git"
            "v0.37.0" "ee7b6633fe11a0d0e754cdb1200ddca83d383b18" &&
            fieldStr? package "subDir" == some "packages/transport-leanin"
          if good then
            pass "the package manifest pins transport-leanin v0.37.0 at revision ee7b6633"
          else do
            fail "the package manifest pins transport-leanin v0.37.0 at revision ee7b6633"
              s!"type={fieldStr? package "type"}, url={fieldStr? package "url"}, inputRev={fieldStr? package "inputRev"}, rev={fieldStr? package "rev"}, subDir={fieldStr? package "subDir"}"
            ok := false

      match findPackage packages "sc_tls" with
      | none =>
          fail "the package manifest materializes inherited sc_tls v0.9.0 at the expected revision"
            "sc_tls entry is absent"
          ok := false
      | some package =>
          let good := gitPinMatches package "https://github.com/scidonia/sc-tls-lean.git"
            "v0.9.0" "d6496a88f9a08288b9fb418a40144095175deb86" &&
            fieldBool? package "inherited" == some true
          if good then
            pass "the package manifest materializes inherited sc_tls v0.9.0 at revision d6496a88"
          else do
            fail "the package manifest materializes inherited sc_tls v0.9.0 at revision d6496a88"
              s!"type={fieldStr? package "type"}, url={fieldStr? package "url"}, inputRev={fieldStr? package "inputRev"}, rev={fieldStr? package "rev"}, inherited={fieldBool? package "inherited"}"
            ok := false

  if ok then
    IO.println "client-leanin import closure check: all assertions passed"
  else
    throw (IO.userError "client-leanin import closure check: at least one assertion failed")

end LlmClientLeaninImportClosure

unsafe def main : IO Unit :=
  LlmClientLeaninImportClosure.run
