import Llm

open Llm.Error
open Llm.Limits
open Llm.Json

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def bytesOf (xs : List UInt8) : ByteArray :=
  xs.foldl (fun acc b => acc.push b) ByteArray.empty

def parseWith (limits : RequestLimits) (s : String) : Except Error JsonNode :=
  parseStrictJson limits s.toUTF8

def parse (s : String) : Except Error JsonNode :=
  parseWith RequestLimits.default s

def expectErr (name : String) {α : Type} (res : Except Error α) (code : ErrorCode) :
    IO Unit := do
  match res with
  | .ok _ => throw <| IO.userError s!"{name}: expected {code.wireName}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected {code.wireName}, got {e.code.wireName}"

def nested (n : Nat) : String :=
  String.join (List.replicate n "[") ++ "1" ++ String.join (List.replicate n "]")

def nestedNode : Nat → JsonNode
  | 0 => .number "1"
  | n + 1 => .array [nestedNode n]

def main : IO Unit := do
  let byteLimit : RequestLimits := { RequestLimits.default with maxBodyBytes := 8 }

  match parseWith byteLimit "12345678" with
  | .error e =>
      throw <| IO.userError s!"exact byte limit rejected: {e.code.wireName}"
  | .ok node =>
      ensure (node == .number "12345678")
        s!"exact byte limit node mismatch: got {repr node}"

  expectErr "byte limit plus one" (parseWith byteLimit "123456789") .requestTooLarge
  expectErr "byte limit exceeded by trailing whitespace"
    (parseWith byteLimit "12345678 ") .requestTooLarge
  expectErr "oversize invalid UTF-8 checked before decoding"
    (parseStrictJson byteLimit
      (bytesOf [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]))
    .requestTooLarge

  let badUtf8 : List (String × List UInt8) := [
    ("invalid byte", [0x22, 0xFF, 0x22]),
    ("overlong two-byte", [0x22, 0xC0, 0x80, 0x22]),
    ("encoded surrogate", [0x22, 0xED, 0xA0, 0x80, 0x22]),
    ("truncated two-byte", [0x22, 0xC3, 0x22]),
    ("bom prefix", [0xEF, 0xBB, 0xBF, 0x7B, 0x7D])
  ]
  for (name, raw) in badUtf8 do
    expectErr ("under-limit invalid UTF-8 " ++ name)
      (parseStrictJson RequestLimits.default (bytesOf raw)) .invalidJson
    pure ()

  match parse (nested 32) with
  | .error e => throw <| IO.userError s!"depth 32 under default rejected: {e.code.wireName}"
  | .ok node =>
      ensure (node == nestedNode 32)
        s!"depth 32 node mismatch: got {repr node}, expected {repr (nestedNode 32)}"
  expectErr "depth 33 under default" (parse (nested 33)) .invalidJson

  let depthLimit2 : RequestLimits := { RequestLimits.default with maxJsonDepth := 2 }
  match parseWith depthLimit2 (nested 2) with
  | .error e => throw <| IO.userError s!"depth 2 under custom rejected: {e.code.wireName}"
  | .ok node =>
      ensure (node == nestedNode 2)
        s!"depth 2 node mismatch: got {repr node}, expected {repr (nestedNode 2)}"
  expectErr "depth 3 under custom depth 2"
    (parseWith depthLimit2 (nested 3)) .invalidJson

  let depthLimit0 : RequestLimits := { RequestLimits.default with maxJsonDepth := 0 }
  match parseWith depthLimit0 "1" with
  | .error e => throw <| IO.userError s!"depth 0 primitive rejected: {e.code.wireName}"
  | .ok node =>
      ensure (node == .number "1") s!"depth 0 primitive mismatch: got {repr node}"
  expectErr "depth 0 container" (parseWith depthLimit0 "[]") .invalidJson

  IO.println "C2c: PASS"
