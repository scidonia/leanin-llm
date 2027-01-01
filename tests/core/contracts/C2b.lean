import Llm

open Llm.Error
open Llm.Limits
open Llm.Json

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def bytesOf (xs : List UInt8) : ByteArray :=
  xs.foldl (fun acc b => acc.push b) ByteArray.empty

def parse (s : String) : Except Error JsonNode :=
  parseStrictJson RequestLimits.default s.toUTF8

def parseObj (s : String) : Except Error (List (String × JsonNode)) :=
  parseStrictObject RequestLimits.default s.toUTF8

def expectErr (name : String) {α : Type} (res : Except Error α) (code : ErrorCode) :
    IO Unit := do
  match res with
  | .ok _ => throw <| IO.userError s!"{name}: expected {code.wireName}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected {code.wireName}, got {e.code.wireName}"

def main : IO Unit := do
  -- Legal trailing JSON whitespace is admitted with its exact parsed structure.
  match parse "{\"a\":1} \t\r\n" with
  | .error e =>
      throw <| IO.userError s!"trailing whitespace rejected: {e.code.wireName}"
  | .ok node =>
      let expected : JsonNode := .object [("a", .number "1")]
      ensure (node == expected)
        s!"trailing whitespace node mismatch: got {repr node}, expected {repr expected}"

  let malformed : List (String × String) := [
    ("two objects", "{\"a\":1} {\"b\":2}"),
    ("trailing token", "{\"a\":1}x"),
    ("empty", ""),
    ("whitespace only", " \t\r\n"),
    ("short true", "tru"),
    ("NaN", "NaN"),
    ("Infinity", "Infinity"),
    ("leading zero", "01"),
    ("trailing dot", "1."),
    ("empty exponent", "1e+"),
    ("array trailing comma", "[1,]"),
    ("object trailing comma", "{\"a\":1,}"),
    ("unterminated string", "\"unterminated"),
    ("bad escape", "\"\\x\""),
    ("unpaired high surrogate", "\"\\ud800\"")
  ]
  for (name, body) in malformed do
    expectErr ("parseStrictJson " ++ name) (parse body) .invalidJson
    pure ()

  expectErr "form-feed trailing whitespace"
    (parseStrictJson RequestLimits.default (bytesOf [0x31, 0x0C])) .invalidJson

  for root in ["[]", "123", "\"x\"", "true", "null"] do
    expectErr ("parseStrictObject non-object root " ++ root) (parseObj root) .invalidBody
    pure ()

  expectErr "parseStrictObject malformed object" (parseObj "{\"a\":1") .invalidJson

  match parseObj "{\"a\":1}" with
  | .error e =>
      throw <| IO.userError s!"object root rejected: {e.code.wireName}"
  | .ok members =>
      let expected : List (String × JsonNode) := [("a", .number "1")]
      ensure (members == expected)
        s!"object root members mismatch: got {repr members}, expected {repr expected}"

  IO.println "C2b: PASS"
