import Llm

open Llm.Error
open Llm.Limits
open Llm.Deployment
open Llm.Request

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def countOccurrences (hay needle : String) : Nat :=
  (hay.splitOn needle).length - 1

def utf8Of (name : String) (bytes : ByteArray) : IO String := do
  match String.fromUTF8? bytes with
  | some text => pure text
  | none => throw <| IO.userError s!"{name}: fixture is not valid UTF-8"

def pathOf (root : System.FilePath) (rel : String) : System.FilePath :=
  System.FilePath.mk (root.toString ++ "/" ++ rel)

def admitBytes (bytes : ByteArray) : Except Error ValidatedRequest :=
  Llm.Request.admit RequestLimits.default {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := bytes
    nativeHeaders := []
  }

def expectError (name : String) (bytes : ByteArray) (code : ErrorCode)
    (param : Option String) : IO Unit := do
  match admitBytes bytes with
  | .ok _ => throw <| IO.userError s!"{name}: expected {code.wireName}, got ok"
  | .error error =>
      ensure (error.code == code)
        s!"{name}: expected {code.wireName}, got {error.code.wireName}"
      ensure (error.param == param)
        s!"{name}: expected param {repr param}, got {repr error.param}"

def main : IO Unit := do
  let repoRoot ← IO.currentDir
  let requestDir := pathOf repoRoot "tests/fixtures/requests"
  let load (name : String) : IO (String × ByteArray) := do
    let bytes ← IO.FS.readBinFile (pathOf requestDir name)
    ensure (!bytes.isEmpty) s!"{name}: fixture is empty"
    let text ← utf8Of name bytes
    pure (text, bytes)

  let (escapedText, escapedBytes) ← load "escaped_duplicate_key.json"
  let escapedNeedle := String.ofList
    (Char.ofNat 92 :: ['u', '0', '0', '6', 'd', 'o', 'd', 'e', 'l'])
  ensure (containsSubstr escapedText escapedNeedle)
    "escaped_duplicate_key.json: missing escaped key spelling control"
  ensure (containsSubstr escapedText "\"model\"")
    "escaped_duplicate_key.json: missing model key control"
  expectError "escaped_duplicate_key.json" escapedBytes .duplicateJsonKey none

  let (nestedText, nestedBytes) ← load "duplicate_nested_key.json"
  ensure (countOccurrences nestedText "\"content\"" >= 2)
    "duplicate_nested_key.json: missing duplicate nested content control"
  expectError "duplicate_nested_key.json" nestedBytes .duplicateJsonKey none

  let (nonObjectText, nonObjectBytes) ← load "non_object_root.json"
  ensure (nonObjectText.startsWith "[")
    "non_object_root.json: root does not start with ["
  expectError "non_object_root.json" nonObjectBytes .invalidBody none

  let (routingText, routingBytes) ← load "routing_override.json"
  ensure (containsSubstr routingText "\"base_url\"")
    "routing_override.json: missing base_url control"
  ensure (containsSubstr routingText "https://upstream.invalid")
    "routing_override.json: missing reserved origin control"
  expectError "routing_override.json" routingBytes .routingOverrideForbidden (some "base_url")

  let (privilegedText, privilegedBytes) ← load "privileged_mode.json"
  ensure (containsSubstr privilegedText "\"web_search\"")
    "privileged_mode.json: missing web_search control"
  expectError "privileged_mode.json" privilegedBytes .unsupportedMode (some "web_search")

  IO.println "C9c: PASS"
