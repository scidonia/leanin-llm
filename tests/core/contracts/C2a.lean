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

def expectRefusal (name : String) {α : Type} (res : Except Error α) : IO Unit := do
  match res with
  | .ok _ => throw <| IO.userError s!"{name}: expected duplicateJsonKey, got ok"
  | .error e =>
      ensure (e.code == .duplicateJsonKey)
        s!"{name}: expected duplicateJsonKey, got {e.code.wireName}"
      ensure (e.param == none)
        s!"{name}: expected param none, got {repr e.param}"

def main : IO Unit := do
  let colliding := [
    ("root escape collision", "{\"model\":\"a\",\"\\u006dodel\":\"b\"}"),
    ("nested object in array collision", "{\"a\":[{\"k\":1,\"\\u006b\":2}]}"),
    ("deep nesting collision", "{\"a\":{\"b\":{\"c\":{\"d\":1,\"\\u0064\":2}}}}"),
    ("empty key collision", "{\"\":1,\"\":2}")
  ]
  for (name, body) in colliding do
    expectRefusal ("parseStrictJson " ++ name) (parse body)
    pure ()
  expectRefusal "parseStrictObject root collision"
    (parseObj "{\"model\":\"a\",\"\\u006dodel\":\"b\"}")

  match parse "{\"a\":{\"x\":1,\"y\":2},\"b\":[{\"z\":1,\"w\":2}]}" with
  | .error e =>
      throw <| IO.userError s!"distinct-key control rejected: {e.code.wireName}"
  | .ok node =>
      let expected : JsonNode :=
        .object [
          ("a", .object [("x", .number "1"), ("y", .number "2")]),
          ("b", .array [.object [("z", .number "1"), ("w", .number "2")]])
        ]
      ensure (node == expected)
        s!"distinct-key control tree mismatch: got {repr node}, expected {repr expected}"

  IO.println "C2a: PASS"
