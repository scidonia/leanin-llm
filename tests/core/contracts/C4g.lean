import Llm

open Llm
open Llm.Error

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
  let accepted : List String := ["synthetic-secret-123", "A", "abc-123_XYZ!~"]
  for secret in accepted do
    match Llm.DeepSeek.Credential.ofSecret secret with
    | .error e =>
        throw <| IO.userError
          s!"credential {repr secret}: expected ok, got {e.code.wireName} param {repr e.param}"
    | .ok credential =>
        let header := Llm.DeepSeek.Credential.authorizationHeaderValue credential
        ensure (header == "Bearer " ++ secret)
          s!"credential {repr secret}: header value {repr header}, expected {repr ("Bearer " ++ secret)}"

  let nulSecret := "abc" ++ String.ofList [Char.ofNat 0] ++ "def"
  let belSecret := "abc" ++ String.ofList [Char.ofNat 7] ++ "def"
  let delSecret := "abc" ++ String.ofList [Char.ofNat 127] ++ "def"
  let rejected : List String := [
    "",
    "has space",
    "line\nbreak",
    "carriage\rreturn",
    "tab\tsecret",
    nulSecret,
    belSecret,
    delSecret,
    "secret-é",
    "secret-😀"
  ]
  for secret in rejected do
    expectRefusal s!"credential {repr secret}"
      (Llm.DeepSeek.Credential.ofSecret secret) .invalidCredential none

  IO.println "C4g: PASS"
