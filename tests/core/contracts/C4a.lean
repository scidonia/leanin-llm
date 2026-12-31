import Llm

open Llm
open Llm.Error
open Llm.Deployment

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def expectRefusal {α : Type} (name : String) (res : Except Error α)
    (code : ErrorCode) (param : Option String := none) : IO Unit := do
  match res with
  | .ok _ =>
      throw <| IO.userError
        s!"{name}: expected {code.wireName} param {repr param}, got ok"
  | .error e =>
      ensure (e.code == code)
        s!"{name}: expected code {code.wireName}, got {e.code.wireName}"
      ensure (e.param == param)
        s!"{name}: expected param {repr param}, got {repr e.param}"

def main : IO Unit := do
  let accepted : List (String × String) := [
    ("https://api.deepseek.com", "https://api.deepseek.com"),
    ("https://api.deepseek.com:8443", "https://api.deepseek.com:8443"),
    ("https://api.deepseek.com:1", "https://api.deepseek.com:1"),
    ("https://api.deepseek.com:65535", "https://api.deepseek.com:65535"),
    ("https://api.deepseek.com:080", "https://api.deepseek.com:80"),
    ("https://localhost", "https://localhost"),
    ("https://127.0.0.1:443", "https://127.0.0.1:443"),
    ("https://a-b.c-d.example", "https://a-b.c-d.example")
  ]
  for (input, expected) in accepted do
    match Origin.ofString input with
    | .error e =>
        throw <| IO.userError
          s!"origin {repr input}: expected ok, got {e.code.wireName} param {repr e.param}"
    | .ok origin =>
        let rendered := Origin.render origin
        ensure (rendered == expected)
          s!"origin {repr input}: rendered {repr rendered}, expected {repr expected}"

  let rejected : List String := [
    "",
    "http://api.deepseek.com",
    "HTTPS://api.deepseek.com",
    "https://",
    "https:///path",
    "https://api.deepseek.com/",
    "https://api.deepseek.com/v1",
    "https://api.deepseek.com?x=1",
    "https://api.deepseek.com#frag",
    "https://user@api.deepseek.com",
    "https://user:pass@api.deepseek.com",
    "https://api.deepseek.com:0",
    "https://api.deepseek.com:65536",
    "https://api.deepseek.com:abc",
    "https://api.deepseek.com:",
    "https://api.deepseek.com:80:90",
    "https://api.deepseek.com: 80",
    "https://api .deepseek.com",
    "https://api.deepseek.com ",
    " https://api.deepseek.com",
    "https://-bad.example",
    "https://bad-.example",
    "https://bad..example",
    "https://.example",
    "https://example.",
    "https://api.deepseek.com\n",
    "https://api.deepseek.com\t",
    "https://héllo.example",
    "https://api.deepseek.com\nX: y"
  ]
  for input in rejected do
    expectRefusal s!"origin {repr input}" (Origin.ofString input)
      .invalidOrigin (some "origin")

  IO.println "C4a: PASS"
