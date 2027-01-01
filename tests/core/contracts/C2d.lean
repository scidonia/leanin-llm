import Llm

open Llm.Error
open Llm.Limits
open Llm.Json

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def parse (s : String) : Except Error JsonNode :=
  parseStrictJson RequestLimits.default s.toUTF8

def parseObj (s : String) : Except Error (List (String × JsonNode)) :=
  parseStrictObject RequestLimits.default s.toUTF8

def main : IO Unit := do
  match parse
    "{\"b\":2.50,\"a\":1e+03,\"z\":\"x\\u0061\",\"n\":-0.0e-0,\"arr\":[true,false,null]}" with
  | .error e =>
      throw <| IO.userError s!"ordered member body rejected: {e.code.wireName}"
  | .ok node =>
      let expected : JsonNode :=
        .object [
          ("b", .number "2.50"),
          ("a", .number "1e+03"),
          ("z", .string "xa"),
          ("n", .number "-0.0e-0"),
          ("arr", .array [.bool true, .bool false, .null])
        ]
      ensure (node == expected)
        s!"ordered member mismatch: got {repr node}, expected {repr expected}"

  match parseObj "{\"\\u0061\":1,\"b\":[2]}" with
  | .error e =>
      throw <| IO.userError s!"escaped-key body rejected: {e.code.wireName}"
  | .ok members =>
      let expected : List (String × JsonNode) :=
        [("a", .number "1"), ("b", .array [.number "2"])]
      ensure (members == expected)
        s!"escaped-key members mismatch: got {repr members}, expected {repr expected}"

  match parse "[123456789012345678901234567890, 1E10, 0]" with
  | .error e =>
      throw <| IO.userError s!"number lexeme array rejected: {e.code.wireName}"
  | .ok node =>
      let expected : JsonNode :=
        .array [
          .number "123456789012345678901234567890",
          .number "1E10",
          .number "0"
        ]
      ensure (node == expected)
        s!"number lexeme array mismatch: got {repr node}, expected {repr expected}"

  IO.println "C2d: PASS"
