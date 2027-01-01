import Llm

open Llm.Error
open Llm.Limits

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def joinComma : List String → String
  | [] => ""
  | [item] => item
  | item :: rest => item ++ "," ++ joinComma rest

def objectOf (entries : List String) : String :=
  "{" ++ joinComma entries ++ "}"

def wideEntries (count : Nat) : List String :=
  (List.range count).map fun i => "\"k" ++ toString i ++ "\":" ++ toString i

def expectedWideMembers (count : Nat) : List (String × Llm.Json.JsonNode) :=
  (List.range count).map fun i => ("k" ++ toString i, .number (toString i))

def expectDuplicate (name : String) (text : String) : IO Unit := do
  let bytes := text.toUTF8
  match Llm.Json.parseStrictJson RequestLimits.default bytes with
  | .ok _ =>
      throw <| IO.userError s!"{name}: parseStrictJson accepted duplicate key"
  | .error error =>
      ensure (error.code == .duplicateJsonKey)
        s!"{name}: parseStrictJson expected duplicate_json_key, got {error.code.wireName}"
      ensure (error.param == none)
        s!"{name}: parseStrictJson expected no param, got {repr error.param}"
  match Llm.Json.parseStrictObject RequestLimits.default bytes with
  | .ok _ =>
      throw <| IO.userError s!"{name}: parseStrictObject accepted duplicate key"
  | .error error =>
      ensure (error.code == .duplicateJsonKey)
        s!"{name}: parseStrictObject expected duplicate_json_key, got {error.code.wireName}"
      ensure (error.param == none)
        s!"{name}: parseStrictObject expected no param, got {repr error.param}"

def expectMembers (name : String) (text : String)
    (expected : List (String × Llm.Json.JsonNode)) : IO Unit := do
  let bytes := text.toUTF8
  match Llm.Json.parseStrictJson RequestLimits.default bytes with
  | .ok (.object members) =>
      ensure (members == expected)
        s!"{name}: parseStrictJson members differ from expected ordered tree"
  | .ok other =>
      throw <| IO.userError s!"{name}: parseStrictJson root is not an object: {repr other}"
  | .error error =>
      throw <| IO.userError
        s!"{name}: parseStrictJson expected ok, got {error.code.wireName} param {repr error.param}"
  match Llm.Json.parseStrictObject RequestLimits.default bytes with
  | .ok members =>
      ensure (members == expected)
        s!"{name}: parseStrictObject members differ from expected ordered tree"
  | .error error =>
      throw <| IO.userError
        s!"{name}: parseStrictObject expected ok, got {error.code.wireName} param {repr error.param}"

def main : IO Unit := do
  let wideDup := objectOf (wideEntries 256 ++ ["\"k0\":999"])
  expectDuplicate "wide duplicate k0 at end" wideDup
  let wideControl := objectOf (wideEntries 257)
  expectMembers "wide distinct control k0..k256" wideControl (expectedWideMembers 257)

  let escapedFirst := objectOf ["\"k\\u0030\":1", "\"k0\":2"]
  expectDuplicate "escaped k0 first, literal k0 later" escapedFirst
  let literalFirst := objectOf ["\"k0\":1", "\"k\\u0030\":2"]
  expectDuplicate "literal k0 first, escaped k0 later" literalFirst
  expectMembers "escaped k0 alone decodes" (objectOf ["\"k\\u0030\":2"])
    [("k0", .number "2")]

  let surrogateFirst := objectOf ["\"\\uD83D\\uDE00\":1", "\"😀\":2"]
  expectDuplicate "surrogate-pair escaped key first, literal astral key later" surrogateFirst
  let astralFirst := objectOf ["\"😀\":1", "\"\\uD83D\\uDE00\":2"]
  expectDuplicate "literal astral key first, surrogate-pair escaped key later" astralFirst
  expectMembers "surrogate-pair escaped key alone decodes" (objectOf ["\"\\uD83D\\uDE00\":2"])
    [("😀", .number "2")]

  let nestedDup := "{\"outer\":{\"a\":1,\"a\":2}}"
  expectDuplicate "nested duplicate at depth 2" nestedDup
  let deeperDup := "{\"a\":{\"b\":{\"c\":1,\"c\":2}}}"
  expectDuplicate "nested duplicate at depth 3" deeperDup
  expectMembers "nested distinct control" "{\"outer\":{\"a\":1,\"b\":2}}"
    [("outer", .object [("a", .number "1"), ("b", .number "2")])]

  let midDup := objectOf ["\"k0\":1", "\"k1\":2", "\"k0\":3", "\"k2\":4"]
  expectDuplicate "duplicate followed by valid members" midDup
  expectMembers "distinct control replacing duplicate key" (
      objectOf ["\"k0\":1", "\"k1\":2", "\"k3\":3", "\"k2\":4"])
    [("k0", .number "1"), ("k1", .number "2"), ("k3", .number "3"), ("k2", .number "4")]

  IO.println "C12b: PASS"
