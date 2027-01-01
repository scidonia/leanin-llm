/-
  Compiler-resolved import-closure and manifest check for the `gateway-leanin` package.

  The package's library modules are the root `LlmGatewayLeanin` and every `.lean` file under
  `LlmGatewayLeanin/`; its check modules are every `.lean` file under `check/`. This check
  enumerates both trees and resolves every module with `Lean.importModules`, so the reported
  closure is the compiler-resolved transitive dependency set rather than a textual import scan.
  The gateway closure must contain the gateway package, the pinned HTTP server, the direct client
  and the pure core, and its manifest must materialize the pinned `leanin` v0.37.0,
  `http-server-leanin`/`http`/`transport-leanin` v0.37.0, inherited `sc_tls` v0.9.0, root core
  path `../..` and direct client path `../client-leanin`, with no OTel, gateway or server entries
  forbidden in the core/client closure. A forbidden-module detector is first shown positive on
  known-positive module names and negative on package names.

  Run from the package directory after all targets are built:
    flock /tmp/maren-heavy-build.lock nix develop "path:$PWD" -c bash -c \
      'cd packages/gateway-leanin && lake build gateway-check gateway-import-closure-check &&
       lake exe gateway-import-closure-check'
-/
import Lean

open Lean

namespace LlmGatewayLeaninImportClosure

private def pass (label : String) : IO Unit :=
  IO.println s!"PASS {label}"

private def fail (label detail : String) : IO Unit :=
  IO.println s!"FAIL {label}: {detail}"

private def moduleNameOf (srcRoot : String) (file : System.FilePath) : Option Name :=
  let path := file.toString
  if path.endsWith ".lean" then
    let stem := (path.dropEnd 5).toString
    let relative := ((stem.dropPrefix? (srcRoot ++ "/")).map (·.toString)).getD stem
    some (String.intercalate "." (relative.splitOn "/")).toName
  else
    none

private def libraryModuleNames : IO (Array Name) := do
  let files ← System.FilePath.walkDir "LlmGatewayLeanin"
  let names := files.filterMap (moduleNameOf "")
  if names.isEmpty then
    throw (IO.userError "no Lean modules were found under LlmGatewayLeanin/")
  return names.push `LlmGatewayLeanin

private def checkModuleNames : IO (Array Name) := do
  let files ← System.FilePath.walkDir "check"
  let names := files.filterMap (moduleNameOf "check")
  if names.isEmpty then
    throw (IO.userError "no Lean modules were found under check/")
  return names

private def forbiddenOtel : Name → Bool :=
  fun module =>
    let path := toString module
    path.startsWith "LlmOtel" || path.startsWith "Otel" ||
      path == "LeanIn.Otel" || path.startsWith "LeanIn.Otel."

private def containsSubstr (text sub : String) : Bool :=
  (text.splitOn sub).length > 1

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

private def forbiddenPackageEntry (package : Json) : Bool :=
  let fields := [fieldStr? package "name", fieldStr? package "url", fieldStr? package "subDir"]
  let tokens := ["otel", "http-otel", "leanin-otel-api"]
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
    [`LlmOtel, `Otel.Tracer, `LeanIn.Otel.Metric]
  let negativeControls : List Name :=
    [`LlmGatewayLeanin, `LlmGatewayLeanin.Route, `HttpServerLeanin, `Http.Server,
     `ImportClosureCheck, `Llm, `LlmClientLeanin]
  if positiveControls.all forbiddenOtel && !negativeControls.any forbiddenOtel then
    pass "the forbidden OTel detector fires on positive controls and not on gateway/server/core controls"
  else do
    fail "the forbidden OTel detector fires on positive controls and not on gateway/server/core controls"
      s!"positive={positiveControls.map forbiddenOtel}, negative={negativeControls.map forbiddenOtel}"
    ok := false

  -- Module discovery.
  let libraryModules ← libraryModuleNames
  let checkModules ← checkModuleNames
  let modules := libraryModules ++ checkModules
  if modules.contains `LlmGatewayLeanin && modules.contains `LlmGatewayLeanin.Route
      && modules.contains `LlmGatewayLeanin.Error && modules.contains `ImportClosureCheck then
    pass "module discovery includes the package root, library modules and the check modules"
  else do
    fail "module discovery includes the package root, library modules and the check modules"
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

  let required : List Name := [
    `LlmGatewayLeanin, `LlmGatewayLeanin.Delivery, `LlmGatewayLeanin.Handoff,
    `LlmGatewayLeanin.Route, `HttpServerLeanin, `LlmClientLeanin, `Llm,
    `Http.Value, `LeanIn.Runtime.Basic
  ]
  let absent := required.filter fun module => !closure.contains module
  if absent.isEmpty then
    pass "the transitive closure contains LlmGatewayLeanin, Delivery, Handoff, Route, HttpServerLeanin, LlmClientLeanin, Llm, Http.Value and LeanIn.Runtime.Basic"
  else do
    fail "the transitive closure contains the gateway, HTTP server, direct client and core modules"
      s!"missing {reprStr (absent.map toString)}"
    ok := false

  let offending := closure.filter forbiddenOtel
  if offending.isEmpty then
    pass s!"the {closure.size}-module transitive closure contains no OTel module"
  else do
    fail "the transitive closure contains no OTel module"
      s!"found {offending.size} offending modules, first {offending[0]!}"
    ok := false

  -- Manifest pins and dependency boundaries.
  let manifestText ← IO.FS.readFile "lake-manifest.json"
  match manifestPackages manifestText with
  | .error detail =>
      fail "the package manifest parses as JSON with a packages array" detail
      ok := false
  | .ok packages =>
      let forbiddenEntries := packages.filter forbiddenPackageEntry
      if forbiddenEntries.isEmpty then
        pass "the package manifest contains no OTel entry"
      else do
        let names := forbiddenEntries.filterMap fun package => fieldStr? package "name"
        fail "the package manifest contains no OTel entry" s!"found {reprStr names}"
        ok := false

      match findPackage packages "«leanin-llm»" with
      | none =>
          fail "the package manifest materializes the root Llm package by path ../.."
            "«leanin-llm» entry is absent"
          ok := false
      | some package =>
          if fieldStr? package "type" == some "path" &&
              fieldStr? package "dir" == some "../.." &&
              fieldBool? package "inherited" == some false then
            pass "the package manifest materializes the root Llm package by path ../.."
          else do
            fail "the package manifest materializes the root Llm package by path ../.."
              s!"type={fieldStr? package "type"}, dir={fieldStr? package "dir"}, inherited={fieldBool? package "inherited"}"
            ok := false

      match findPackage packages "«client-leanin»" with
      | none =>
          fail "the package manifest materializes the direct client package by path ../client-leanin"
            "«client-leanin» entry is absent"
          ok := false
      | some package =>
          if fieldStr? package "type" == some "path" &&
              fieldStr? package "dir" == some "../client-leanin" &&
              fieldBool? package "inherited" == some false then
            pass "the package manifest materializes the direct client package by path ../client-leanin"
          else do
            fail "the package manifest materializes the direct client package by path ../client-leanin"
              s!"type={fieldStr? package "type"}, dir={fieldStr? package "dir"}, inherited={fieldBool? package "inherited"}"
            ok := false

      match findPackage packages "leanin" with
      | none =>
          fail "the package manifest pins leanin v0.37.0 at the expected revision"
            "leanin entry is absent"
          ok := false
      | some package =>
          if gitPinMatches package "https://github.com/scidonia/leanin"
              "v0.37.0" "2e26b6a4ba14334a3b6ccef70828019dda986a52" then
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
          if gitPinMatches package "https://github.com/scidonia/sc-http-lean.git"
              "v0.37.0" "ee7b6633fe11a0d0e754cdb1200ddca83d383b18" &&
              (fieldStr? package "subDir").isNone then
            pass "the package manifest pins http v0.37.0 at revision ee7b6633"
          else do
            fail "the package manifest pins http v0.37.0 at revision ee7b6633"
              s!"url={fieldStr? package "url"}, subDir={fieldStr? package "subDir"}, rev={fieldStr? package "rev"}"
            ok := false

      match findPackage packages "«http-server-leanin»" with
      | none =>
          fail "the package manifest pins http-server-leanin v0.37.0 at the expected revision"
            "«http-server-leanin» entry is absent"
          ok := false
      | some package =>
          if gitPinMatches package "https://github.com/scidonia/sc-http-lean.git"
              "v0.37.0" "ee7b6633fe11a0d0e754cdb1200ddca83d383b18" &&
              fieldStr? package "subDir" == some "packages/http-server-leanin" then
            pass "the package manifest pins http-server-leanin v0.37.0 at revision ee7b6633"
          else do
            fail "the package manifest pins http-server-leanin v0.37.0 at revision ee7b6633"
              s!"url={fieldStr? package "url"}, subDir={fieldStr? package "subDir"}, rev={fieldStr? package "rev"}"
            ok := false

      match findPackage packages "«transport-leanin»" with
      | none =>
          fail "the package manifest pins transport-leanin v0.37.0 at the expected revision"
            "«transport-leanin» entry is absent"
          ok := false
      | some package =>
          if gitPinMatches package "https://github.com/scidonia/sc-http-lean.git"
              "v0.37.0" "ee7b6633fe11a0d0e754cdb1200ddca83d383b18" &&
              fieldStr? package "subDir" == some "packages/transport-leanin" then
            pass "the package manifest pins transport-leanin v0.37.0 at revision ee7b6633"
          else do
            fail "the package manifest pins transport-leanin v0.37.0 at revision ee7b6633"
              s!"url={fieldStr? package "url"}, subDir={fieldStr? package "subDir"}, rev={fieldStr? package "rev"}"
            ok := false

      match findPackage packages "sc_tls" with
      | none =>
          fail "the package manifest materializes inherited sc_tls v0.9.0 at the expected revision"
            "sc_tls entry is absent"
          ok := false
      | some package =>
          if gitPinMatches package "https://github.com/scidonia/sc-tls-lean.git"
              "v0.9.0" "d6496a88f9a08288b9fb418a40144095175deb86" &&
              fieldBool? package "inherited" == some true then
            pass "the package manifest materializes inherited sc_tls v0.9.0 at revision d6496a88"
          else do
            fail "the package manifest materializes inherited sc_tls v0.9.0 at revision d6496a88"
              s!"url={fieldStr? package "url"}, rev={fieldStr? package "rev"}, inherited={fieldBool? package "inherited"}"
            ok := false

  if ok then
    IO.println "gateway-leanin import closure check: all assertions passed"
  else
    throw (IO.userError "gateway-leanin import closure check: at least one assertion failed")

end LlmGatewayLeaninImportClosure

unsafe def main : IO Unit :=
  LlmGatewayLeaninImportClosure.run
